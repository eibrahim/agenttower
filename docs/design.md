# agenttower - design

One menu bar view of every AI coding session running on this machine, with a
"needs you" attention state, click-to-jump, and desk notifications.
Local-only by design: everything on this Mac, at the desk.

## Architecture

```
claude hooks ─┐
codex hooks   ├─> ~/.agenttower/sessions/<sid>.json ──> SwiftBar plugin (2s)
hermes hooks ─┘        (state, cwd, pid, pstart)         menu bar: 🔴 N
                                                          │
                                       click ─> bin/agenttower-switch <pid> <sid>
                                                tmux pane? select + focus term
                                                else focus the owning app
```

Three moving parts, no daemon and no server:

- **`bin/agenttower-hook <agent>`** runs inside every agent session. It reads the
  hook JSON on stdin, walks up the process tree to find the agent process, and
  writes one JSON file per session (atomic tmp+rename, `umask 077`).
- **`plugins/agenttower.2s.sh`** is the SwiftBar plugin: it renders the menu and
  is also the janitor, pruning sessions whose process is gone.
- **`bin/agenttower-switch <pid> <sid>`** resolves the pid's tty to a tmux pane
  across every socket, selects it, and brings the terminal forward.

`install.sh` copies the two `bin/` scripts to `~/.agenttower/bin` and points the
agents' hook configs there, so the checkout is not load-bearing after install.

## State semantics

| State | Set by |
|---|---|
| `idle` | session start |
| `running` | a prompt was submitted / an LLM call began |
| `done` | the turn ended |
| `needs_you` | the agent is blocked on you |

`needs_you` is deliberately narrow. Claude Code fires a `Notification` hook both
for permission prompts *and* after 60 seconds of idling; only messages matching
permission / question / approval count, because treating the idle nudge as a
blocker turned every parked session permanently red. Hermes maps
`pre_approval_request` to `needs_you`, except `surface: smart` approvals, which
its auxiliary model decides without the user. Codex has no notification event,
so Codex sessions never go red.

Visiting a session clears its red (`needs_you` -> `done`), keyed on the session
id: one process can host several sessions, so acknowledging by pid would clear
siblings the user never looked at.

Desk notifications fire once per transition into `needs_you`, for Claude and
Hermes. Codex is excluded because the ChatGPT app already notifies on turn-end.

## Liveness and pruning

A session file is removed when its pid is dead, when the pid's command no longer
mentions that agent, or when the pid was recycled - detected by comparing the
process start time recorded at write time (`pstart`). Files that fail to parse
are skipped, never deleted: the failure is more likely ours (a missing `jq`)
than theirs, and deleting on that assumption once emptied the whole state dir.

## Deliberate limits

- Sessions already running at install time are invisible until they restart -
  hooks load at session start.
- Hermes fires the same hooks inside its messaging gateway (Slack and friends),
  where there is no window to jump to. Only `on_session_start` carries a
  reliable `platform`, so that event alone decides whether a session is local;
  later events may only update a file that already exists.
- Codex `app-server` helpers are not tracked. They mint a session id per turn,
  so the attention unit is the surface that owns them.
- Automatic tmux re-attach assumes Ghostty (`--args -e` is its syntax). Other
  terminals are focused and told the attach command.
- The menu polls every 2 seconds rather than watching the directory. Simpler,
  and cheap enough at this scale.
