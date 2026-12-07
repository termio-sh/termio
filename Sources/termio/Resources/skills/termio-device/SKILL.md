---
name: termio
description: See and drive the sibling agent tabs running alongside you on this machine via the `termio tab` CLI — list them and their status, start a new agent or plain-terminal tab, send a prompt or an answer into one, and set your own status. Use when delegating work to another tab, or checking on what other tabs are doing. Do not use merely because a task could run in parallel. Requires running inside a tab that termiod hosts (TERMIOD_SESSION_ID set).
---

# Driving sibling tabs (termio tab)

If `TERMIOD_SESSION_ID` is not set in your environment, you are not running
inside a tab that termiod hosts — say so and stop instead of trying to drive tabs
you cannot see.

You are running inside a tab hosted by `termiod` on this machine, alongside
other tabs on the same host. Coordinate with them through the `termio
tab` CLI. The installed CLI is the authority on syntax: where this text and
`termio tab --help` disagree, trust the CLI.

**Tabs here are scoped to this machine, not to a project.** The daemon lists
every tab it hosts, so read the names and working directories before acting
on one — there is no project filter to lean on.

- `termio tab ls --all --json` — every tab on this host, with its status
  (`working` / `idle` / `needs_you` / `done` / `failed` / `unknown`), name, and
  pid. Tabs are addressed by id or by name; both work everywhere a target
  is taken. A name two tabs share is refused as ambiguous, so give each
  tab you create its own name, or use the id. On a Mac where the Termio app runs, `send`, `read` and `close`
  act on the app's tabs instead: there, take targets from `termio tab
  ls --json`.
- `termio tab read <target>` — print a tab's screen.
- `termio tab send <target> "<text>"` — type into a tab as if the user
  had. Use it to answer a sibling that is blocked on a question. `--no-enter`
  types the text without pressing Enter.
- `termio tab create --name <name> --cwd <dir> -- <program> [args…]` — start
  a new tab and print its id. With no `--` argv it starts a login shell.
- `termio tab close <target>` — end a tab and its process group.
- `termio agent report <state>` — report your own state. Valid states are
  `working`, `attention` (you need the user), `done`, and `idle`.

## When to use this

- **Delegating.** A task that is genuinely separate work — a long build, an
  independent investigation — can go to a new tab so the user watches it in
  its own pane.
- **Supervising.** Before reporting that something is done, check whether a
  sibling you started is still `working` or has gone `needs_you`.
- **Unblocking.** A sibling sitting at `needs_you` is waiting on a human. If you
  can answer it from what you already know, `send` the answer.

Do not spawn a tab merely because two things *could* happen at once. A
tab the user did not ask for and does not watch is noise.

## What is not available here

Unlike the same skill on a Mac running the termio app, there is **no** transcript
reader and **no** project-scoped listing: `termiod` hosts tabs, and the
project a tab belongs to is not yet readable back from it. Do not guess at a
sibling's conversation contents — ask it with `send`, or read what the user
tells you.
