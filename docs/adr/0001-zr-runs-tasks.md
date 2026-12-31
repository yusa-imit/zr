# 0001: zr runs tasks

- **Status**: accepted
- **Date**: 2026-12-31

## Context

zr 1.114.0 has 56 commands and 186,000 lines with its tests. It says that it replaces managers of
toolchains, task runners and build systems for monorepos. Tried out one by one:

- Running tasks works: the graph, side-by-side runs, `matrix`, conditions, retries, timeouts,
  workflows, `watch`, `init` from a Makefile.
- The rest is thin or broken. `schedule` writes a file and never runs anything. Plugins are read from
  the configuration and never called. The answers of the MCP server had the wrong form. The remote
  cache uploads empty files and never downloads. A toolchain is installed without a look at its
  checksum. Tracking the resources of a task adds 100 ms to each one.
- Nobody uses those parts. The one user runs tasks, in one repository or across several.

## Decision

zr is a task runner for one repository and for several, nothing else. These parts go, one part in one
change, so that each can be taken back alone:

| Part | Lines |
|---|---|
| the servers for agents and editors (`mcp`, `lsp`) | 4,700 |
| plugins and their registry | 8,600 |
| side commands: `analytics`, `publish`, `codeowners`, `conformance`, `lint`, `context`, `bench`, `ci`, `template`, `schedule`, `monitor`, `artifacts`, `secrets`, `estimate` | 19,100 |
| full-screen views and editors | 10,900 |
| toolchains: `tools`, `deps`, `setup`, `doctor` | 11,000 |
| remote cache, remote tasks, resource limits, checkpoints, replay, live reload | 12,600 |

`workspace` and `affected` stay as they are and get nothing new.

## What follows

- The next release is 2.0.0. A `zr.toml` that uses a removed section or setting gets an error that names it.
- To get a part back: `git show v1.114.0:PATH`.
- After the cuts, the parser that is written by hand is replaced by sigil's TOML reader. Fewer settings
  have to move then.
