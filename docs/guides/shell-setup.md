# zr in your shell

## The tab key

zr completes commands, options, values, and the names of tasks, workflows, tags, profiles, workspace members
and aliases. Add one line to the settings of your shell:

```bash
# ~/.bashrc
eval "$(zr completion bash)"
```

```zsh
# ~/.zshrc
eval "$(zr completion zsh)"
```

```fish
# ~/.config/fish/config.fish
zr completion fish | source
```

```powershell
# $PROFILE
zr completion powershell | Out-String | Invoke-Expression
```

`zr completion bash --install` writes it for you, also for zsh and fish.

## Short names

An alias stands for a command of zr, or for several:

```bash
zr alias add dev "run build && run serve"
zr alias add prod "run build --profile=production"
zr dev
zr alias list
```

What you write after an alias goes to its last command. Aliases are yours and count in every project. zr
keeps them in `~/.zr/aliases.toml`, and you can also write them into `~/.zrconfig` by hand:

```toml
# ~/.zrconfig
[alias]
dev = "run build && run serve"
```

## The last run again

```bash
zr '!!'    # what ran last
zr '!-2'   # the one before it
```

They need the quotes, because `!` has a meaning of its own in bash and zsh.
