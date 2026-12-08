---
title: The sidebar follows the host
status: draft
type: design
created: 2026-12-06
updated: 2026-12-08
related:
  - 20261025-termiod-owns-the-view.md
  - 20260713-loose-terminal-entity.md
---

# The sidebar follows the host

> Remove the Mac Workspace, the Terminals section and the Chats section. The
> sidebar shows one section per host, and each section draws that host's view.

## Decision

- Remove the workspace as something the user sees: the switcher, Settings ▸
  Workspaces, and creating, renaming, removing or moving between workspaces.
  The `Workspace` struct stays as the record of one machine.
- Remove the Terminals section and the Chats section.
- Give every host one sidebar section. This Mac comes first, then each remote
  host.
- A host section lists that host's loose sessions, then its projects. Both come
  from the host's `view:host`.
- Keep Pinned as one section at the top. It holds pins from every host.

## Why

`20261025-termiod-owns-the-view.md` moved projects, groups and loose groups
into termiod. After that, a Mac workspace owns nothing. It is a client filter
over views the hosts already own. That doc left its name as open question 4.

The filter costs more than it gives:

- `TermioStore+Workspaces.swift` (714 lines), `WorkspaceMigration.swift`
  (507), `WorkspaceSwitcher.swift` (620) and `WorkspaceSettingsTab.swift`
  (242) exist for it.
- `Workspace.isAutoCreated` exists only so that an empty workspace can be swept.
  Its comment records two bugs, where a workspace the user had named became
  sweepable.
- A workspace hides every other host. A session that needs you on another box
  is shown only through the `waitingElsewhere` rows in Pinned.

Rex has no workspace. Its server knows `session`, `window` and `block`. Its
client has strings such as "Choose a host", "Add Remote Host" and "All hosts
are offline". I read those strings in the Rex binary. I have not seen the Rex
sidebar render, so this doc takes the model from the API, not from a screen.

tmux and Rex make the same choice. The top level is the server, and it holds
named units that each have a directory. In termio that unit is the project.

The Terminals and Chats sections split loose sessions by kind. A loose shell
and a loose agent are the same object in the view: a group with no project.
Two sections for one object is surface area. The split also moves a row when a
shell becomes an agent, which `Workspace.chats` has to work around.

## Names

| Name | Meaning |
| --- | --- |
| **host** | one termiod on one machine; one sidebar section |
| **project** | a directory registered on a host |
| **group** | an arranged set of panes, in a project or loose |
| **loose session** | a group with no project; today a row under Terminals or Chats |
| **session** | one PTY and its process |

The word **workspace** leaves the Mac app. Session protocol §B keeps its own
meaning of the word, a directory scope.

## The sidebar

```
PINNED
  termio            ⌄
  ● claude  fix/paste
THIS MAC            ⌄        + 
  zsh  ~
  claude  ~/.termio/chats
  termio            ⌄
    claude
    zsh
  blog              ⌄
DEVBOX              ⌄        +
  codex  ~/api
  api               ⌄
```

- Each host section has a header with the host's name and a collapse control.
  Its right-click menu opens New Terminal and Open Project… on that host, and
  closes its loose sessions.
- When only This Mac is known, its header is hidden.
- The sidebar's `+` opens a new terminal in the session you are in, as in Rex:
  its project, its directory, its machine. It is the same verb as ⌘T, and it
  has no pull-down. New SSH Connection and Open Project… stay in the File
  menu.
- A host bar at the foot of the column holds a globe button. Its menu lists
  every host with that host's own verbs, then Connect to…, Add Host… and
  Remote Hosts….
- An unreachable host keeps its section with the rows it last had. Greying it
  and collapsing it by default are not built yet.
- Loose sessions come first in a section, in their saved order. Projects
  follow: pinned first, then by name.
- Projects keep their current rows: folder header, groups and sessions inside.
- A row in a remote host's section carries no device mark, because the header
  names the machine. Rows in This Mac's section and in Pinned keep their marks.

## Host switcher

Changed on 2026-12-08. The sidebar shows one host at a time: machine, then
its projects, then their tabs. This replaces the bullets above that put every
host on screen and gave each remote host a header.

- A switcher at the top of the column names the shown host. It appears only
  when there is more than one host.
- Its menu lists every host, with a checkmark on the shown one, then the shown
  host's verbs: New Terminal, Open Project… and Close Loose Tabs.
- Picking a host selects the tab last selected there, else its first tab. A
  host with no tabs is shown with nothing selected, so its projects stay
  reachable even while the box is offline. The sidebar never names one host
  while the window shows another host's terminal.
- Each window shows the host of its own tab. Selecting a tab on another host
  by any other path (the palette, a link, a notification) moves the switcher
  too.
- Pinned shows only the shown host's pins.
- A hidden host with a tab that needs you puts a dot on the switcher, and its
  menu row carries a Needs You badge. This keeps the reason the workspace
  switcher was removed: a blocked tab must not be hidden.
- Rex has a host filter (`SidebarHostFilterPopover`) and a switch-host command.
  I read those names in its binary; I have not seen them render.


- A workspace keeps one loose list, `Workspace.looseSessions`, for shells and
  agents together.
- ⌘T or `+` with nothing selected, or with a loose session selected, makes a
  loose shell.
- A loose agent now comes only from the phone, or from splitting a loose agent
  that already exists. It gets `spawnDirectory` set to `~/.termio/chats`. That directory
  stays: an agent loose in `$HOME` can read and write `~/.ssh`. If the
  directory is gone, the spawn recreates it rather than falling back to `$HOME`.
- A shell that becomes an agent stays in its row.
- A plain `ssh` shell is a PTY on this Mac, so it is filed under This Mac. Its
  row names the host it reaches.
- Close Loose Tabs in the host section's menu replaces Close All Terminals
  and Close All Chats.

## What goes

- `Workspace.terminals`, `Workspace.chats`, `isAutoCreated`, `MachineMemory`.
- `workspaceSelections` in `StateFile`, and the per-window workspace in
  `WindowContext`.
- The switcher in the sidebar band, File ▸ Workspace, New Workspace…, Rename
  and Remove Workspace, Move to Workspace, Settings ▸ Workspaces.
- The Terminals and Chats section headers and their collapse state.
- The "Terminals" and "Chats" groups in session navigation and the command
  palette. Loose sessions are listed under their host's name instead.
- The `waitingElsewhere` rows. Every host is on screen, so a session that needs
  you is visible in its own section.

- New Chat (⌘N, its File menu agents submenu, the palette verb, the Settings ▸
  Agents default-agent picker) and New Terminal at Home. ⌘T and `+` open a
  terminal in the session you are in; an agent starts inside a project. The
  Welcome page drops its agent chips for the same reason. ⌘N and ⌘1…9 stay
  unbound on the terminal surface.

## What stays

- The `Workspace` struct, now one per machine. Renaming it is a separate change.
- `currentWorkspaceID`. It now means the machine the selection is on, and it
  decides where ⌘O and New Terminal land. It never filters the sidebar.
- One selection per window. Every window shows every host, and the active
  window owns the selection, as #852 made it.
- Connect to… and Settings ▸ Devices. Connect to… moves from the switcher into
  the host bar's menu.
- ⌘1…9 stay unbound on the terminal surface. They no longer switch workspaces.
- `~/.termio/chats` as the spawn directory for a loose agent.
- Pins. They are stored per host in the view (`project.set pinned`) and drawn
  in one Pinned section.

## Migration

1. `WorkspaceMigration.reconcile` merges every workspace of one machine into
   the first one listed for it, on every load. That one keeps its id, because
   wire ids and `ControlScope.id` embed it. The sidebar shows the machine's
   name, not the workspace name.
2. This Mac always gets a workspace, so a local shell always has a section.
3. `terminals` and `chats` decode into one loose list, terminals first. A chat
   from an older file gets `spawnDirectory = ~/.termio/chats`.
4. The list is written back under the `terminals` key, so an older build still
   reads every row.
5. Keep the old `state.json` untouched for two releases as a recovery path, as
   the view design already does.

## Relation to the view phases

Phase 1 of the view design has merged (#794, #806, #811). Phase 2 adds
arrangement ops and changes the same sidebar code. Do this change first, as
its own PR, so that phase 2 draws one tree per host and never a workspace.

termiod does not change. Its view already has `projects` and `loose`.

## Risks

- **A long sidebar.** With many hosts, every section is on screen at once.
  Collapsed sections and greyed unreachable hosts are the answer. Neither is
  tested with more than two hosts.
- **Lost working sets.** A user with two workspaces on one machine loses the
  split. No replacement is planned.
- **Migration drops rows.** A wrong merge loses sidebar rows. The two-release
  copy of `state.json` is the recovery path. The migration needs a test that
  imports a real `StateFile` with several workspaces.
- **The phone.** The companion wire names workspaces: `RosterProject` carries
  its workspace, and each workspace sends a Terminals and a Chats section id
  (`Shared/Sources/TermioShared/WireProtocol.swift`). The Mac now sends one
  workspace per host, named for the host, and splits the loose list into the
  two wire sections by agent. iOS is unchanged until phase 6 of the view design
  retires the companion wire.

## Open questions

1. Does anyone keep more than one workspace on one machine? If yes, should a
   host section carry folders of its own? This doc says no.
2. Should loose sessions and projects share one order in a section, as Rex
   sessions do? This doc keeps loose sessions first, which needs no new field
   in the view.
3. Should the order of host sections be stored, or always This Mac first and
   then by name?
