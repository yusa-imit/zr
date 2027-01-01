# Commands

`zr <command> --help` prints what stands here. The tests compare the two.

## For every command

These options can stand before the command or after it. A value can have a blank in front in place of the
`=`, and nothing after a single letter, as in `-j4`.

| Option | What it does |
|---|---|
| `--affected=<ref>` | Only members changed since this commit |
| `--config=<path>` | Read the settings from this file |
| `--context=<n>`, `-C` | Show n lines around these |
| `--dry-run`, `-n` | Show what would run |
| `--force` | Run tasks that are up to date too |
| `--format=<text\|json>`, `-f` | Print text or JSON |
| `--grep=<text>` | Show only lines with this |
| `--grep-v=<text>` | Show only lines without this |
| `--help`, `-h` | Show the help |
| `--highlight=<text>` | Mark this in the output |
| `--jobs=<n>`, `-j` | Run at most n tasks at once |
| `--no-color` | Print no colors |
| `--profile=<name>`, `-p` | Use the settings of a profile |
| `--quiet`, `-q` | Print only errors |
| `--show-env` | Show the variables of each task |
| `--show-outputs` | Show the outputs that tasks share |
| `--silent`, `-s` | Show only the output of failures |
| `--verbose`, `-v` | Show more, such as each command that runs |

The text of `--grep`, `--grep-v` and `--highlight` can be several, as in `--grep='error|warning'`.

The variable `ZR_PROFILE` stands for `--profile`. A command that cannot show what it would do refuses
`--dry-run`, and one that prints no JSON refuses `--format=json`. With it, only the JSON is on stdout, and
what the tasks print is on stderr.

zr prints colors when stdout is a terminal that has some. The variable
[`NO_COLOR`](https://no-color.org) stands for `--no-color`.

## zr without a command

`zr` alone runs the task `default`, or the only task that there is. With several tasks and no `default` it
prints all commands. `zr w/<name>` is short for `zr workflow <name>`, `zr !!` runs the last task again, and
`zr !-2` the one before it.

## zr affected

```text
Usage: zr affected <task> [options]
       zr affected --list [options]

Runs a task in the workspace members that have changed.

Options:
  --base <ref>              Compare with this commit or branch (default: HEAD)
  --include-dependents      Also the members that depend on a changed one
  --include-dependencies    Also the members that a changed one depends on
  --exclude-self            Not the changed ones themselves
  --list                    Only list the members
  --param <name=value>      Give a parameter of the task a value
  --input <name=value>      Answer a question of a task beforehand
  --yes                     Say yes to all tasks that ask first
  --non-interactive         Ask nothing. What needs a yes is left out
  -h, --help                Show this help

Examples:
  zr affected test --base origin/main
  zr affected lint --include-dependents
  zr affected --list --base main
```

## zr alias

```text
Usage: zr alias <subcommand>

Short names for commands of zr.

Subcommands:
  list, ls                     List all aliases
  show, get <name>             Show one
  add, set <name> <command>    Make one or change it
  remove, rm <name>            Remove one

Put the command in quotes. With `&&` it can be several, and `zr` in front of them is not
needed. What stands after an alias goes to the last command.

Aliases can also stand in the table `alias` of ~/.zrconfig. They come first.

Examples:
  zr alias add dev "run build && run test --only"
  zr alias add prod "run build --profile=production"
  zr dev
```

## zr cache

```text
Usage: zr cache clear [task]... [options]
       zr cache status

What is kept of the tasks with `cache = true`.

  clear     Delete the results of these tasks, or of all
  status    Show how many results there are

Options of clear:
  --workspace          The results of all workspace members
  --member <path>      The results of one workspace member

  -h, --help           Show this help
```

## zr cd

```text
Usage: zr cd <member>

Prints the path of a workspace member. A program cannot change the folder of its shell, so
let the shell do it.

Options:
  -h, --help    Show this help

Examples:
  cd "$(zr cd frontend)"
```

## zr clean

```text
Usage: zr clean [options]

Deletes what zr has written down.

Options:
  --cache          The results of tasks with `cache = true`
  --history        What has run in this project, and what failed last
  --synthetic      The workspace that `zr workspace sync` has made
  --toolchains     The toolchains that a version up to 1.114.0 has installed
  --plugins        The plugins that a version up to 1.114.0 has installed
  -a, --all        All of these
  -n, --dry-run    Show what would be deleted, and delete nothing
  -h, --help       Show this help

Examples:
  zr clean --all --dry-run
  zr clean --cache --history
```

## zr completion

```text
Usage: zr completion <bash|zsh|fish|powershell> [options]

Prints what a shell needs to complete the words of zr.

Options:
  --install     Put it into the settings of bash, zsh or fish
  -h, --help    Show this help

Examples:
  zr completion bash >> ~/.bashrc
  zr completion zsh --install
```

## zr env

```text
Usage: zr env [options]
       zr env --task <name> --export [bash|zsh|fish]
       zr env --functions [bash|zsh|fish]

Shows the environment that a task gets.

Options:
  --task <name>      With the variables of this task
  --layers           Show where each variable comes from, with --task
  --resolve <var>    Show the value of one variable
  --export           Print commands for a shell, which sets the variables with them
  --functions        Print a function zr_<task> for each task
  -h, --help         Show this help

Without the name of a shell it takes the one of $SHELL.

Examples:
  zr env --task test --resolve NODE_ENV
  eval "$(zr env --task build --export)"
  eval "$(zr env --functions)"
```

## zr explain

```text
Usage: zr explain <task>... [options]

Shows what would run for these tasks, and in which order.

Options:
  --tree        Show only the names, each above those that it needs
  --json        Print JSON
  -h, --help    Show this help
```

## zr export

```text
Usage: zr export [options]

Prints the environment as commands for a shell.

Options:
  --task <name>     With the variables of this task
  --shell <name>    bash (default), zsh, fish or powershell
  -h, --help        Show this help

Examples:
  zr export --task build > env.sh
  zr export --shell powershell > env.ps1
```

## zr graph

```text
Usage: zr graph [options]

Shows what needs what: members of a workspace, or tasks.

Without options it shows them level by level. Those of one level can run at the same time.

Options:
  --type=<type>        workspace, which is the default if there is one, or tasks
  --format=<format>    text (default), ascii, dot, json, mermaid or html
  --ascii              Short for --format=ascii, a tree
  --json               Short for --format=json
  --from=<name>        Only this one and those that need it
  --to=<name>          Only this one and those that it needs
  --depth=<n>          Go only n steps away with --from and --to
  --group=<name>       Only this group, as `build.debug` is in `build`
  --affected <ref>     Mark the members that have changed since this commit or branch
  --cycles-only        Only look for some that need each other
  -h, --help           Show this help

Examples:
  zr graph --format=html > graph.html
  zr graph --type=tasks --to=deploy --format=mermaid
```

## zr help

```text
Usage: zr help <task>

Shows what a task does, with parameters and examples.
```

## zr history

```text
Usage: zr history [stats|clear] [options]

Shows what has run in this project.

  stats          Show how often each task has run, and how long it took
  clear          Delete the history

Options:
  --limit=<n>    Show the last n runs (default: 20)
  --tag=<tag>    Show only runs with this tag, see `zr run --add-tag`
  --json         Print JSON
  -h, --help     Show this help
```

## zr init

```text
Usage: zr init [options]

Makes a zr.toml in this folder.

Options:
  --detect           Make tasks that fit the languages in the folder
  --from-npm         Take over the scripts of package.json
  --from-make        Take over the targets of a Makefile
  --from-just        Take over the recipes of a justfile
  --from-task        Take over the tasks of a Taskfile.yml
  --config <path>    The file to make (default: zr.toml)
  -n, --dry-run      Print what would be in the file, and make none
  -h, --help         Show this help
```

## zr list

```text
Usage: zr list [pattern] [options]

Lists the tasks and workflows of the project.

Which ones:
  --fuzzy                 Names that are like the pattern
  --search=<text>         With this text in the name, the description or the command
  --tags=<tags>           With all of these tags, which have commas between them
  --exclude-tags=<tags>   Without any of these tags
  --group=<name>          In this group, as `build.debug` is in `build`
  --recent[=<n>]          The n that ran last (default: 10)
  --frequent[=<n>]        The n that ran most often (default: 10)
  --slow[=<ms>]           Those that take longer than this (default: 30000)
  -a, --all               Internal ones too

What is shown:
  --sort=<key>            By name (default), freq, time, recent or priority
  --tree                  The dependencies as a tree
  --group-by-tags         The tasks under each tag
  --status                Whether a task is up to date
  --show-cache            Whether there is a result in the cache
  --show-env              The variables of each task
  --source                The included file that a task comes from
  --last-run-tags         The tags of the last run
  -v, --verbose           Examples, parameters and dependencies
  --json                  Print JSON

Instead of tasks:
  --profiles              The names of the profiles
  --members               The folders of the workspace members
  -h, --help              Show this help
```

## zr man

```text
Usage: zr man <task>

Prints a man page for a task, with parameters and examples.
```

## zr repo

```text
Usage: zr repo <command> [options]

Several repositories, which a zr-repos.toml names.

  sync      Clone those that are missing, and pull the others
  status    Show the state of all of them
  graph     Show how they depend on each other
  run       Run a task in all of them

`zr repo <command> --help` tells more about one.
```

### zr repo graph

```text
Usage: zr repo graph [options]

Shows how the repositories depend on each other.

Options:
  -f, --format <name>    text (default), ascii, dot, json, mermaid or html
  --tags <tags>          Only those with one of these tags, which have commas between them
  -c, --config <path>    The file with the repositories (default: zr-repos.toml)
  -h, --help             Show this help
```

### zr repo run

```text
Usage: zr repo run <task> [options]

Runs a task in all repositories, those that others need first.

Options:
  --affected [<ref>]     Only those that have changed since this commit or branch
  --repos <names>        Only these, which have commas between them
  --tags <tags>          Only those with one of these tags
  --param <name=value>   Give a parameter of the task a value
  --input <name=value>   Answer a question of a task beforehand
  --yes                  Say yes to all tasks that ask first
  --non-interactive      Ask nothing. What needs a yes is left out
  -j, --jobs <n>         Run at most n tasks of a repository at once
  -n, --dry-run          Show what would run, and run nothing
  -c, --config <path>    The file with the repositories (default: zr-repos.toml)
  -h, --help             Show this help
```

### zr repo status

```text
Usage: zr repo status [options]

Shows the branch and the changes of every repository.

Options:
  -c, --config <path>    The file with the repositories (default: zr-repos.toml)
  -h, --help             Show this help
```

### zr repo sync

```text
Usage: zr repo sync [options]

Clones repositories that are missing, and pulls the others.

Options:
  --clone-missing        Leave those alone that are there
  --no-pull              Pull nothing
  -c, --config <path>    The file with the repositories (default: zr-repos.toml)
  -h, --help             Show this help
```

## zr run

```text
Usage: zr run <task> [parameter]... [options]
       zr run --tag=<tag> [options]

Runs a task and what it depends on, side by side if possible.

Instead of one task it can be several with commas between them, `build,lint`, or a pattern,
`test-*`. They run one after the other, and what they share runs once. All tasks of a group,
`db.*`, start together. Parameters are `name=value`, or values in the order in which the task
has them.

Which tasks:
  --tag=<tag>             Those with this tag. With several, those that have all of them
  --exclude-tag=<tag>     Without this tag
  --dir=<path>            Those that run in this folder or below
  --skip=<task>           All but this one. Several with commas, or a pattern, are fine too
  --only                  Without the tasks that it depends on
  --retry-failed          Those that failed in the last run, or were left out for that

What they get:
  --param <name>=<value>  A parameter
  --input <name>=<value>  The answer to a question of `input_prompt`
  --env <NAME>=<value>    A variable. It comes before those in zr.toml
  --env-file <path>       Variables from a file
  -- <word>...            The rest of the line, in the variable ZR_ARGS
  --yes                   Yes to every question of `confirm`
  --non-interactive       Ask nothing: take the defaults, and leave out what needs a yes

How they run:
  -n, --dry-run           Show what would run, and run nothing
  --explain               Show the plan, and run nothing
  -j, --jobs=<n>          At most n at once (default: as many as there are processors)
  -p, --profile=<name>    With the settings of a profile
  --force                 Also what is up to date
  --fail-fast             Stop as soon as one of several fails

What is shown:
  --output-on-failure     The output of a task only if it fails
  --summary               A table of all tasks at the end
  --show-env              The variables of each task
  --show-outputs          What tasks with `share_output` hand on
  --json                  The result as JSON
  --junit <path>          The result as JUnit XML, in this file
  --notify                A notification of the system for each task
  --add-tag=<tag>         A tag for this run, see `zr history --tag`
  -h, --help              Show this help, or with a task its parameters

Examples:
  zr run deploy env=production
  zr run build,test,lint --fail-fast
  zr run test --only -- --verbose
```

Ctrl+C, `kill` and closing the terminal end zr together with its tasks. Each task gets the signal, with all
that it has started, and has the time to clean up. Its hooks run too, and nothing else starts. Then zr ends by
the same signal. To kill the tasks without waiting for them, do it once more after half a second. On Windows zr
ends at once.

## zr shell-hook

```text
Usage: zr shell-hook <bash|zsh|fish>

Prints what a shell needs to load a project's environment.

Options:
  -h, --help    Show this help

Examples:
  eval "$(zr shell-hook bash)"
```

## zr show

```text
Usage: zr show <task> [options]

Shows the settings of a task, or what is in its `output_file`.

The settings have the form of a zr.toml, with those from a template or a mixin.

Options:
  --output           Show what the task has written
  -h, --help         Show this help

Options for --output:
  --search <text>    Only lines with this text, and mark it
  --filter <text>    Only lines with this text
  --head <n>         Only the first n lines
  --tail <n>         Only the last n lines
  --follow           Go on while the file grows
  --no-pager         Print a long text at once
```

## zr status

```text
Usage: zr status [options]

Shows the number of tasks, and how the last run went.

Options:
  --json             Print JSON
  --config <path>    The file with the settings (default: zr.toml)
  -h, --help         Show this help
```

## zr tags

```text
Usage: zr tags [tag] [options]

Lists all tags, or the tasks with one tag.

Options:
  --sort=<key>    name (default), or count, which puts the most used tag first
  --json          Print JSON
  -h, --help      Show this help

Examples:
  zr tags
  zr tags ci
  zr tags --sort=count
```

## zr upgrade

```text
Usage: zr upgrade [options]

Replaces zr by its latest version, after a question. Needs the program curl.

Options:
  --check            Only say whether there is a newer version
  --version <ver>    Take this version, as in 1.114.0
  --prerelease       Also look at versions that are not final
  -h, --help         Show this help
```

## zr validate

```text
Usage: zr validate [options]

Checks the settings, and says what is wrong with them.

Options:
  --strict           Count warnings as errors
  --schema           Show all sections and settings that there are
  --show-includes    Show the files that the tasks come from
  --config <path>    The file with the settings (default: zr.toml)
  -h, --help         Show this help
```

## zr version

```text
zr v1.114.0
```

## zr watch

```text
Usage: zr watch <task> [path]... [options]

Runs a task, and again each time a file changes.

  path                   What to watch (default: the folder of the project)

Options:
  -r, --restart          End a task that still runs when a file changes, such as a server
  -j, --jobs <n>         Run at most n tasks at once
  -p, --profile <name>   Use a profile
  -h, --help             Show this help

Examples:
  zr watch build
  zr watch test src tests
  zr watch --restart dev
```

## zr which

```text
Usage: zr which <task>

Shows which file a task is in, and its settings.

Options:
  --config <path>    The file with the settings (default: zr.toml)
  -h, --help         Show this help
```

## zr workflow

```text
Usage: zr workflow <name> [options]
       zr w/<name>

Runs a workflow of the settings.

Options:
  --matrix-show          Show the combinations of the matrix, and run nothing
  -n, --dry-run          Show what would run, and run nothing
  --yes                  Say yes to all that ask first: tasks and stages
  --non-interactive      Ask nothing. What needs a yes is left out
  --input <name=value>   Answer a question of a task beforehand
  -j, --jobs <n>         Run at most n tasks at once
  -p, --profile <name>   Use a profile
  -h, --help             Show this help
```

## zr workspace

```text
Usage: zr workspace list
       zr workspace run <task>
       zr workspace sync [path]

Several projects in one folder, the members of a workspace.

  list    Show the folders of the members
  run     Run a task in every member that has it
  sync    Get the repositories of a zr-repos.toml, and make a workspace of them

`zr --affected <ref> workspace run <task>` leaves out the members that have not changed.
```

### zr workspace run

```text
Usage: zr workspace run <task> [options]

Runs a task in every member of the workspace that has it.

Options:
  --param <name=value>   Give a parameter of the task a value
  --input <name=value>   Answer a question of a task beforehand
  --yes                  Say yes to all tasks that ask first
  --non-interactive      Ask nothing. What needs a yes is left out
  -j, --jobs <n>         Run at most n tasks of a member at once
  -n, --dry-run          Show what would run, and run nothing
  -h, --help             Show this help

`zr --affected <ref> workspace run <task>` leaves out the members that have not changed.
```
