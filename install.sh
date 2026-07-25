#!/bin/bash
# agenttower installer. Idempotent. Run with --dry-run to see every change first.
#
# Installs a self-contained runtime under $AGENTTOWER_HOME (default ~/.agenttower)
# and points each agent's hooks at it, so moving or deleting this checkout
# afterwards cannot break your agent sessions.
set -euo pipefail

DRY=""
case "${1:-}" in
  --dry-run) DRY=1 ;;
  "") ;;
  *) echo "usage: $0 [--dry-run]" >&2; exit 2 ;;
esac

REPO="$(cd "$(dirname "$0")" && pwd)"
HOME_DIR="${AGENTTOWER_HOME:-$HOME/.agenttower}"
BACKUPS="$HOME_DIR/backups"
RUNTIME="$HOME_DIR/bin"
HOOK="$RUNTIME/agenttower-hook"
# unique per run: a backup of a read-only config is itself read-only, so a
# second install in the same second could not overwrite it and died
TS="$(date +%s)-$$"
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
CODEX_DIR="${CODEX_HOME:-$HOME/.codex}"
HERMES_DIR="${HERMES_HOME:-$HOME/.hermes}"
CHANGED=""

say()  { printf '%s\n' "$*"; }
note() { CHANGED="$CHANGED
  - $*"; }
# Write through the destination so a symlinked dotfile stays a symlink. A
# failed redirect must abort: on the left of && it is exempt from set -e, which
# would let us report success while the config was never updated.
write_through() { # $1 source tmp  $2 destination
  if ! cat "$1" > "$2"; then
    rm -f "$1"
    say "FAILED writing $2 (read-only? no space?) - aborting" >&2
    exit 1
  fi
  rm -f "$1"
}
# state records cwds, session ids and approval text: owner-only
umask 077

# --- preflight: fail before touching anything -------------------------------
command -v jq >/dev/null 2>&1 || {
  say "agenttower needs jq. Install it first:  brew install jq" >&2; exit 1; }
if [ -n "${AGENTTOWER_HOME:-}" ] && [ "$AGENTTOWER_HOME" != "$HOME/.agenttower" ]; then
  say "NOTE: AGENTTOWER_HOME is a test seam, not a supported install location." >&2
  say "      Agent sessions and login-launched SwiftBar will not inherit it, so" >&2
  say "      they would read ~/.agenttower instead. Continuing anyway." >&2
fi
for f in "$CLAUDE_DIR/settings.json" "$CODEX_DIR/hooks.json"; do
  if [ -s "$f" ]; then
    if ! jq -e . "$f" >/dev/null 2>&1; then
      say "refusing to touch $f - it is not valid JSON. Fix or move it first." >&2
      exit 1
    fi
  fi
done

# SwiftBar is required, and Homebrew is the only way this script can install it.
# Checking here matters: failing after the hook merge leaves a half install.
SB=""
for c in /Applications/SwiftBar.app "$HOME/Applications/SwiftBar.app"; do
  [ -d "$c" ] && SB="$c" && break
done
if [ -z "$SB" ] && [ -z "${AGENTTOWER_NO_GUI:-}" ] && ! command -v brew >/dev/null 2>&1; then
  say "SwiftBar is not installed and Homebrew is missing - nothing has been changed." >&2
  say "Install SwiftBar from https://swiftbar.app, then re-run this script." >&2
  exit 1
fi

# --- runtime ----------------------------------------------------------------
if [ -n "$DRY" ]; then
  say "would create $HOME_DIR/{sessions,backups,bin} (mode 700)"
  say "would copy bin/agenttower-hook + bin/agenttower-switch -> $RUNTIME/"
else
  mkdir -p "$HOME_DIR/sessions" "$BACKUPS" "$RUNTIME"
  chmod 700 "$HOME_DIR" "$HOME_DIR/sessions" "$BACKUPS" "$RUNTIME"
  cp "$REPO/bin/agenttower-hook" "$REPO/bin/agenttower-switch" "$RUNTIME/"
  chmod +x "$RUNTIME/agenttower-hook" "$RUNTIME/agenttower-switch"
  note "installed runtime: $RUNTIME/{agenttower-hook,agenttower-switch}"
fi

# --- hooks: JSON agents (Claude Code, Codex) --------------------------------
merge_hooks() { # $1 config file  $2 agent  $3... event names
  local file="$1" agent="$2"; shift 2
  local events; events=$(printf '"%s",' "$@"); events="[${events%,}]"
  if [ -n "$DRY" ]; then say "would hook $file -> $HOOK $agent  ($*)"; return; fi
  mkdir -p "$(dirname "$file")"
  [ -s "$file" ] || echo '{}' > "$file"
  cp "$file" "$BACKUPS/$(basename "$file").$TS"
  jq --arg cmd "$HOOK $agent" --argjson events "$events" '
    .hooks = (.hooks // {}) |
    .hooks |= with_entries(
      .value |= ((. // []) | map(.hooks = ((.hooks // []) | map(select(((.command // "")
                   | test("/agenttower-hook +(claude|codex|hermes)$")) | not))))
                 | map(select((.hooks | length) > 0)))) |
    reduce $events[] as $e (.;
      .hooks[$e] = ((.hooks[$e] // []) + [{hooks: [{type: "command", command: $cmd, timeout: 5}]}])) |
    .hooks |= with_entries(select(.value != []))
  ' "$file" > "$file.tmp.$$"
  write_through "$file.tmp.$$" "$file"
  say "hooked: $file"
  note "edited $file (.hooks entries; backup in $BACKUPS)"
}

if [ -d "$CLAUDE_DIR" ] || command -v claude >/dev/null 2>&1; then
  merge_hooks "$CLAUDE_DIR/settings.json" claude \
    SessionStart UserPromptSubmit Notification Stop SessionEnd
else
  say "skipped Claude Code (no $CLAUDE_DIR and no claude on PATH)"
fi

if [ -d "$CODEX_DIR" ] || command -v codex >/dev/null 2>&1; then
  merge_hooks "$CODEX_DIR/hooks.json" codex SessionStart UserPromptSubmit Stop
else
  say "skipped Codex (no $CODEX_DIR and no codex on PATH)"
fi

# --- hooks: Hermes (YAML, and its own consent prompt) -----------------------
# pre_tool_call/post_tool_call are deliberately NOT subscribed: they would
# spawn a subprocess per tool call to report a state pre_llm_call already gives.
HERMES_EVENTS="on_session_start pre_llm_call post_llm_call pre_approval_request post_approval_response on_session_end on_session_finalize on_session_reset"
if [ -f "$HERMES_DIR/config.yaml" ]; then
  HCMD="$HOOK hermes"
  if grep -q "\"$HCMD\"" "$HERMES_DIR/config.yaml"; then
    say "hooked: $HERMES_DIR/config.yaml (already)"
  elif grep -q 'agenttower-hook' "$HERMES_DIR/config.yaml"; then
    # An older install wrote commands pointing into the checkout. Repoint them
    # at the installed runtime, or Hermes breaks when the clone moves.
    if [ -n "$DRY" ]; then
      say "would repoint existing agenttower hooks in $HERMES_DIR/config.yaml at $HOOK"
    else
      cp "$HERMES_DIR/config.yaml" "$BACKUPS/hermes-config.yaml.$TS"
      # replace the whole quoted command: a path with spaces would defeat any
      # pattern that stops at whitespace, leaving a mangled hook behind
      sed -E "s#\"[^\"]*/agenttower-hook hermes\"#\"$HCMD\"#g" \
        "$HERMES_DIR/config.yaml" > "$HERMES_DIR/config.yaml.tmp.$$"
      write_through "$HERMES_DIR/config.yaml.tmp.$$" "$HERMES_DIR/config.yaml"
      say "repointed: $HERMES_DIR/config.yaml -> $HOOK"
      note "repointed existing hermes hooks at the installed runtime"
      say "  Hermes will re-ask for approval, since the command path changed."
      grep -q '^# >>> agenttower >>>' "$HERMES_DIR/config.yaml" ||
        say "  NOTE: those entries are unmarked, so ./uninstall.sh cannot delete
        them automatically - it will tell you which lines to remove."
    fi
  elif grep -qE '^hooks:' "$HERMES_DIR/config.yaml"; then
    say "SKIP Hermes: config.yaml already has a hooks: block - add these by hand:" >&2
    for ev in $HERMES_EVENTS; do say "    $ev: [{command: \"$HCMD\", timeout: 5}]" >&2; done
  elif [ -n "$DRY" ]; then
    say "would append a marked hooks: block to $HERMES_DIR/config.yaml ($HERMES_EVENTS)"
  else
    cp "$HERMES_DIR/config.yaml" "$BACKUPS/hermes-config.yaml.$TS"
    { say ""; say "# >>> agenttower >>>  (remove this block to uninstall)"
      say "hooks:"
      for ev in $HERMES_EVENTS; do
        say "  $ev:"
        say "    - command: \"$HCMD\""
        say "      timeout: 5"
      done
      say "# <<< agenttower <<<"; } >> "$HERMES_DIR/config.yaml"
    say "hooked: $HERMES_DIR/config.yaml"
    note "appended a marked hooks: block to $HERMES_DIR/config.yaml (backup in $BACKUPS)"
  fi
  # Hermes gates shell hooks behind its OWN approval prompt. That prompt is a
  # security boundary, so we do not write its allowlist - it asks you once.
  say "  Hermes will ask you to approve this hook on its next start."
  say "  Inspect with:  hermes hooks list"
  say "  Undo with:     hermes hooks revoke '$HCMD'"
else
  say "skipped Hermes (no $HERMES_DIR/config.yaml)"
fi

# --- SwiftBar ---------------------------------------------------------------
if [ -z "$SB" ]; then
  if [ -n "$DRY" ]; then
    say "would install SwiftBar (brew install --cask swiftbar)"
  elif [ -n "${AGENTTOWER_NO_GUI:-}" ]; then
    say "SwiftBar not installed (AGENTTOWER_NO_GUI set, skipping)"
  else
    brew install --cask swiftbar
    for c in /Applications/SwiftBar.app "$HOME/Applications/SwiftBar.app"; do
      [ -d "$c" ] && SB="$c" && break
    done
    note "installed SwiftBar via Homebrew"
  fi
fi

plugdir="${AGENTTOWER_PLUGIN_DIR:-$(defaults read com.ameba.SwiftBar PluginDirectory 2>/dev/null || true)}"
# A plugins/ dir inside ANY agenttower checkout holds tracked source, not an
# installed copy. An earlier version pointed SwiftBar at one; move it out so
# deleting that clone cannot take the menu bar with it - and so we never write
# into someone's working tree.
in_checkout() { [ -n "$1" ] && [ -e "$1/../.git" ] && [ -f "$1/../bin/agenttower-hook" ]; }
if in_checkout "$plugdir"; then
  say "SwiftBar was pointed at a checkout ($plugdir); moving it to $HOME_DIR/plugins"
  plugdir=""
fi
if [ -z "$plugdir" ]; then
  plugdir="$HOME_DIR/plugins"
  if [ -n "$DRY" ]; then
    say "would set SwiftBar PluginDirectory to $plugdir"
  else
    mkdir -p "$plugdir"
    [ -n "${AGENTTOWER_NO_GUI:-}" ] || defaults write com.ameba.SwiftBar PluginDirectory -string "$plugdir"
    note "set SwiftBar PluginDirectory to $plugdir"
  fi
fi

SRC="$REPO/plugins/agenttower.2s.sh"
target="$plugdir/agenttower.2s.sh"
if [ "$target" = "$SRC" ]; then
  say "plugin: already served from $target"
elif [ -n "$DRY" ]; then
  say "would install the plugin to $target"
else
  mkdir -p "$plugdir"
  # never write through someone else's file (or an old symlink into the repo)
  if [ -e "$target" ] || [ -L "$target" ]; then
    if ! cmp -s "$target" "$SRC"; then
      if cp -L "$target" "$BACKUPS/agenttower.2s.sh.$TS" 2>/dev/null; then
        say "backed up the existing $target"
        # Only claim it as the USER's plugin if it is not one of ours. An
        # upgrade displaces our own older copy, and recording that would make
        # uninstall restore a stale agenttower instead of their original file.
        if grep -q 'xbar.title>agenttower<' "$BACKUPS/agenttower.2s.sh.$TS" 2>/dev/null; then
          say "  (that was an older agenttower plugin)"
        else
          printf '%s\n' "$BACKUPS/agenttower.2s.sh.$TS" > "$HOME_DIR/.replaced-plugin"
        fi
      fi
    fi
    rm -f "$target"
  fi
  cp "$SRC" "$target"
  chmod +x "$target"
  # manifest: uninstall removes exactly this file and nothing else
  printf '%s\n' "$target" > "$HOME_DIR/.installed-plugin"
  [ -n "${AGENTTOWER_NO_GUI:-}" ] || defaults write com.ameba.SwiftBar MakePluginExecutable -bool true
  note "installed plugin: $target"
fi

# Survive reboots. SwiftBar's own Launch-at-Login is SMAppService-managed and
# not settable from a shell, so register a plain login item instead - visible
# and removable in System Settings > General > Login Items.
if [ -n "$DRY" ] || [ -n "${AGENTTOWER_NO_GUI:-}" ]; then
  [ -n "$DRY" ] && say "would add a login item for ${SB:-SwiftBar}"
elif osascript -e 'tell application "System Events" to get the name of every login item' 2>/dev/null | grep -q SwiftBar; then
  say "login item: SwiftBar (already)"
else
  if osascript -e "tell application \"System Events\" to make login item at end with properties {path:\"$SB\", hidden:false}" >/dev/null 2>&1; then
    # record that WE created it, so uninstall never deletes a pre-existing one
    : > "$HOME_DIR/.owns-login-item"
    say "login item: SwiftBar"
    note "added a SwiftBar login item"
  else
    say "WARN: could not add the SwiftBar login item - add it in System Settings" >&2
  fi
fi

if [ -n "$DRY" ]; then
  say ""; say "Dry run: nothing was changed."
  exit 0
fi

[ -n "${AGENTTOWER_NO_GUI:-}" ] || open -a "${SB:-SwiftBar}" 2>/dev/null || true

say ""
say "installed. Changes made:$CHANGED"
say ""
say "Sessions started from now on appear in the menu bar. Already-running ones"
say "report nothing until they restart - hooks load at session start."
say "Uninstall with ./uninstall.sh"
