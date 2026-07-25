# agenttower

Every local AI coding session in one macOS menu bar item, sorted by which one
needs you. Click a session to jump straight to its tmux pane.

Works with Claude Code, Codex, and Hermes. State comes from each agent's own
hooks, not from scraping terminal output, so "needs you" means the agent
actually asked for something.

```
🔴 1
──────────────────────────
🔴 ✴️ payments-api - needs you · 2m
   claude · ~/src/payments-api
   Claude needs your permission to use Bash
🔵 🌀 docs-site - running · 45s
   codex · ~/src/docs-site
⚪ ✴️ dotfiles - idle · 12m
   claude · ~/src/dotfiles
──────────────────────────
🟢 ✴️ scratchpad - done · 3h · desktop
   claude · ~/src/scratchpad
```

- 🔴 **needs you** - a permission prompt, question, or approval request
- 🟢 **done** - the turn finished; your move, whenever you get to it
- 🔵 **running**
- ⚪ **idle**

Agent icons: ✴️ Claude Code · 🌀 Codex · 🪽 Hermes

The menu bar shows the red count if anything is blocked; otherwise the running
count, then the done count, and a plain ⚪ when everything is idle.

Rows are grouped: terminal sessions first (the ones you can jump to),
then `· desktop` (Claude/ChatGPT app sessions - a click focuses the app), then
`· bg` (headless or scheduled - no window to jump to).

Clicking a row also clears its red, so the count goes down as you triage.

## Requirements

- macOS (Apple Silicon or Intel)
- [`jq`](https://jqlang.github.io/jq/) - `brew install jq` (macOS 15+ ships it)
- [SwiftBar](https://swiftbar.app) - installed for you via Homebrew if missing
- Homebrew, only if SwiftBar or `jq` is missing
- At least one of: Claude Code, Codex CLI, Hermes
- `tmux` optional. Without it, clicking a row focuses the owning app instead of
  a specific pane.

## Install

```sh
git clone https://github.com/eibrahim/agenttower.git
cd agenttower
./install.sh --dry-run   # prints every change it would make
./install.sh
```

Nothing leaves your machine. There is no server, no daemon, and no telemetry -
just JSON files under `~/.agenttower/sessions` that the menu bar reads.

### What install.sh changes

It copies the runtime to `~/.agenttower/bin` and points your agents at *that*, so
you can move or delete this clone afterwards without breaking anything. Every
config it edits is backed up to `~/.agenttower/backups` first.

| Change | When |
|---|---|
| Creates `~/.agenttower/{bin,sessions,backups}`, mode 700 | always |
| Adds hook entries to `~/.claude/settings.json` | you have Claude Code |
| Adds hook entries to `~/.codex/hooks.json` | you have Codex |
| Appends a marked `hooks:` block to `~/.hermes/config.yaml` | you have Hermes |
| Installs SwiftBar via Homebrew | SwiftBar is missing |
| Sets SwiftBar's `PluginDirectory` to `~/.agenttower/plugins` | it was unset |
| Copies the plugin into your existing SwiftBar plugin dir | you already use SwiftBar |
| Sets SwiftBar's `MakePluginExecutable` preference | always |
| Repoints `PluginDirectory` off a checkout, into `~/.agenttower/plugins` | it pointed at a clone |
| Prints Hermes YAML for you to paste by hand | your `config.yaml` already has a `hooks:` block |
| Adds a SwiftBar login item (so the bar survives reboots) | not already present |

It is safe to re-run: nothing is duplicated, and it aborts before touching
anything if `jq` is missing, a config is not valid JSON, or SwiftBar and
Homebrew are both absent. Re-run it after `git pull` to update the installed
copy - the runtime is a copy, not a symlink.

The two SwiftBar preferences above are left as they are on uninstall, since
they are global to SwiftBar rather than ours to own.

**Hermes users:** Hermes requires you to approve each shell hook before it runs.
agenttower does *not* write that approval for you - Hermes will ask once on its
next start. Inspect with `hermes hooks list`, undo with
`hermes hooks revoke '<path>/agenttower-hook hermes'`.

Relocated agent config dirs are honoured: `CLAUDE_CONFIG_DIR`, `CODEX_HOME`,
`HERMES_HOME`.

## Did it work?

1. `~/.agenttower/bin/agenttower-hook` exists and the menu bar shows a ⚪ or a count.
2. **Start a new agent session.** Sessions that were already running are
   invisible until they restart - hooks load at session start.
3. Run `./plugins/agenttower.2s.sh` in a terminal to see the raw menu output.
4. `ls ~/.agenttower/sessions` should show one JSON file per live session.

## Troubleshooting

| Symptom | Cause |
|---|---|
| A running session never appears | It started before install. Restart it. |
| Menu shows ⚠️ / "jq not found" | `brew install jq` |
| Clicking a row does nothing | Not a Ghostty user? Set `AGENTTOWER_TERMINAL` (below). |
| No desk notifications | Allow notifications for Script Editor / osascript in System Settings > Notifications |
| Nothing at all after a reboot | Check SwiftBar is in System Settings > General > Login Items |
| A Hermes session never appears | It is waiting on Hermes' hook approval - see above |

## Configuration

Settings live in `~/.agenttower/config`, which is sourced as shell. It has to be
a file rather than exported variables: SwiftBar launches the click handler with
no shell environment, so a profile export would never reach it.

```sh
# ~/.agenttower/config
AGENTTOWER_TERMINAL=iTerm     # terminal a click brings to the front (default Ghostty)
AGENTTOWER_MUTE=1             # silence desk notifications
```

`DRYRUN=1 ~/.agenttower/bin/agenttower-switch <pid> <session-id>` prints the window
actions a click would take instead of performing them, starting with the
terminal it resolved. It still marks that session as seen, exactly as a real
click would. State always lives in `~/.agenttower`.

**Limits worth knowing:** automatic tmux re-attach (when no client is attached)
uses `--args -e`, which is Ghostty-specific; other terminals get focused and a
notification with the attach command. Codex sessions never turn red - Codex has
no notification hook - and Codex `app-server` helpers are deliberately not
tracked, since they mint a session id per turn.

## Uninstall

```sh
./uninstall.sh --dry-run
./uninstall.sh
```

Removes only what was added: our hook entries, the plugin (verified to be ours,
and restoring any same-named plugin it displaced), the login item if agenttower
created it, and `~/.agenttower/{bin,sessions}`. It edits your current configs in place rather
than restoring a whole backup, so changes you made since installing survive.
Your backups stay in `~/.agenttower/backups`. SwiftBar itself is left alone
(`brew uninstall --cask swiftbar`).

## How it works

Each agent's hooks run `agenttower-hook`, which writes one small JSON file per
session (state, cwd, pid, process start time). The SwiftBar plugin re-renders
every 2 seconds, prunes sessions whose process is gone, and emits a click
action per row. No daemon, no server - the "database" is a directory.

See [docs/design.md](docs/design.md).

## Tests

```sh
./test.sh
```

Runs against an isolated state dir in a temp dir with a synthetic agent
process - it never touches your real sessions, configs, or SwiftBar prefs.

Three variables exist only for that harness, and are not supported install
options: `AGENTTOWER_HOME` (relocate state - agents and GUI-launched SwiftBar
cannot inherit it, so a real install must use the default), `AGENTTOWER_PLUGIN_DIR`
(skip the SwiftBar preference lookup), and `AGENTTOWER_NO_GUI` (skip `defaults`,
login items, and launching the app).

## Prior art

Several menu bar monitors for AI coding agents exist, including
[scari/AgentBar](https://github.com/scari/AgentBar),
[sotthang/so-agentbar](https://github.com/sotthang/so-agentbar), and
[michalstrnadel/AgentBar](https://github.com/michalstrnadel/AgentBar). agenttower
is a ~500-line shell tool rather than an app, and its distinguishing feature is
jumping into the exact tmux pane a session lives in.

Not affiliated with or endorsed by Anthropic, OpenAI, or any agent vendor;
product names are used only to identify what the tool talks to.

## License

MIT - see [LICENSE](LICENSE).
