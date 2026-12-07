---
title: Tab id and link (termio:tab_…)
status: done
type: design
created: 2026-12-07
updated: 2026-12-07
related:
  - 20260801-session-deep-link.md
  - 20261028-cli-follows-the-object-model.md
  - 20261025-termiod-owns-the-view.md
---

# Tab id and link (termio:tab_…)

> One word, one id and one link for a sidebar row, in everything a person or an
> agent sees. Built in #887. Replaces the link format of
> `20260801-session-deep-link.md`.

## The word

A sidebar row is one terminal: one PTY and its process (Swift `Session`). People
call it a **tab**.

- The model is Chrome's split view, not Rex's. In Termio, one tab is one
  terminal, and "Group with" joins tabs into one split. In Rex, one tab
  (`window` in its API) holds many panes (`block`).
- "block" and "window" are Rex API words that its UI never shows. "window" also
  means `NSWindow` on a Mac. Neither is a UI word here.
- Scope is the words people and agents see: UI (zh-Hans 标签页), CLI, env, links,
  docs, skills. Internal Swift and Rust type names keep `Session`. termiod's
  protocol keeps its own vocabulary: session ops, `TERMIOD_SESSION_ID`, view
  `group` and `pane`, "session host".

## The id

A tab id is a [TypeID](https://github.com/jetify-com/typeid): `tab_` plus the row
UUID's 128 bits in lowercase Crockford base32, 26 characters.

```
0188bac7-4afa-78aa-bc3b-bd1eef28d881  →  tab_01h2xcejqtf2nbrexx3vqjhp41
```

- The row UUID does not change. Only its printed form does. An app-created
  daemon session is still named by the UUID string, so the CLI decodes a tab id
  to find it.
- The prefix makes the id say what it is. It needs no URL escaping, and a
  double-click selects all of it.
- Encoders: `Sources/termio/TermioStore/TabID.swift` and `termiod/src/tab.rs`.
  Both pass the same four vectors (all zeros, one, the spec vector, all ones).
- A daemon session with no UUID name, which termiod started without the app,
  has no tab id. The CLI addresses it by daemon id or name and prints no link.

## The link

The link is an opaque URI with no `//`, like `mailto:`:

```
termio:tab_01h2xcejqtf2nbrexx3vqjhp41
termio-dev:tab_01h2xcejqtf2nbrexx3vqjhp41      (dev channel)
termio:tab_01h2xcejqtf2nbrexx3vqjhp41?host=devbox   (host hint, reserved)
```

- The id is unique everywhere, so it alone names the tab. The host is only
  routing, and a client that knows its hosts can ask each one. `?host=` is a
  reserved hint for the first lookup; parsers strip `?…` today.
- The link survives a host rename and a tab moving to another host.

Alternatives we rejected:

| Form | Why not |
| --- | --- |
| `termio://window:xxx` | `window:xxx` parses as host `window` with port `xxx`; a port must be a number. |
| `termio://<host>/tab_…` | Breaks when the host is renamed; `localhost` names the phone on the phone. |
| `termio:///tab_…` | An empty authority means "this machine", which is wrong on the phone. |
| `termio:/<host>/tab_…` | Same rename problem, and it bends URL convention. |
| `urn:termio:tab:…` | Needs IANA registration; macOS cannot route `urn:` to an app. |
| `https://termio.sh/t/…` | Needs a domain and a server; Termio runs no hosted control plane. |
| `/tab/<id>` path segment | The TypeID prefix already names the kind. |
| `/<project>/<tab>` path tree | A tab can move; a flat id survives the move. |

The pairing invite `termio://device?…` is a different object and is unchanged,
because shipped iPhone builds parse it.

## Addressing a target

A command that takes a target (`send`, `read`, `close`, `focus`, …) tries, in
order:

1. a link in this channel's scheme,
2. a `tab_` id, full or a prefix of 8+ characters after `tab_` (more than one
   match is the "ambiguous" error),
3. a daemon session id or name, or the displayed title.

A bare UUID prefix no longer addresses a tab.

## CLI and environment

- `termio tab …` replaces `termio session …`. Subcommands keep their names. No
  `sessions` or `tabs` alias, one spelling per command (#862).
- `TERMIO_TAB` replaces `TERMIO_SESSION` and carries the tab id.
  `TERMIO_SESSION_CHANNEL` and `TERMIOD_SESSION_ID` stay.
- App-socket op names and JSON keys stay (`sessions`, `caller_session`,
  `session_closed`). They are wire names, not words a person reads.

## No backward compatibility

The old forms stop working, by decision:

- `termio://session/<uuid>`, `termio session`, and `TERMIO_SESSION`.
- A tab started before the update keeps `TERMIO_SESSION` until it restarts, so an
  agent in it cannot address siblings.
- `termio -H <box> tab …` needs the box on this version.
- Old doc URLs redirect (`first-session` → `first-tab`, `session-control` →
  `tab-control`, #890).
