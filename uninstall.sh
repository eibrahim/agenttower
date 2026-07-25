#!/bin/bash
# agenttower uninstaller. Removes only what install.sh added.
#
# It edits your current config in place - it never restores a whole timestamped
# backup, because that would also revert changes you made after installing.
# Backups are left in $AGENTTOWER_HOME/backups so you can diff them by hand.
set -euo pipefail

DRY=""
case "${1:-}" in
  --dry-run) DRY=1 ;;
  "") ;;
  *) echo "usage: $0 [--dry-run]" >&2; exit 2 ;;
esac

REPO="$(cd "$(dirname "$0")" && pwd)"
HOME_DIR="${AGENTTOWER_HOME:-$HOME/.agenttower}"
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
CODEX_DIR="${CODEX_HOME:-$HOME/.codex}"
HERMES_DIR="${HERMES_HOME:-$HOME/.hermes}"

say() { printf '%s\n' "$*"; }
# A failed redirect on the left of && is exempt from set -e; aborting here
# stops us reporting a config as cleaned and then deleting the runtime it
# still points at.
write_through() { # $1 source tmp  $2 destination
  if ! cat "$1" > "$2"; then
    rm -f "$1"
    say "FAILED writing $2 (read-only?) - aborting, nothing else removed" >&2
    exit 1
  fi
  rm -f "$1"
}
command -v jq >/dev/null 2>&1 || { say "uninstall needs jq" >&2; exit 1; }

# --- JSON agents: drop our hook entries, keep everything else ---------------
for file in "$CLAUDE_DIR/settings.json" "$CODEX_DIR/hooks.json"; do
  [ -s "$file" ] || continue
  grep -q 'agenttower-hook' "$file" 2>/dev/null || continue
  if [ -n "$DRY" ]; then say "would remove agenttower hook entries from $file"; continue; fi
  jq '
    .hooks |= ((. // {}) | with_entries(
      .value |= ((. // []) | map(.hooks = ((.hooks // []) | map(select(((.command // "")
                   | test("/agenttower-hook +(claude|codex|hermes)$")) | not))))
                 | map(select((.hooks | length) > 0))))
      | with_entries(select(.value != [])))
  ' "$file" > "$file.tmp.$$" || { rm -f "$file.tmp.$$"; say "could not rewrite $file - left untouched" >&2; exit 1; }
  write_through "$file.tmp.$$" "$file"
  say "cleaned: $file"
done

# --- Hermes: delete our marked block ----------------------------------------
hy="$HERMES_DIR/config.yaml"
if [ -f "$hy" ] && grep -q '^# >>> agenttower >>>' "$hy"; then
  if [ -n "$DRY" ]; then
    say "would delete the marked agenttower block from $hy"
  else
    sed '/^# >>> agenttower >>>/,/^# <<< agenttower <<</d' "$hy" > "$hy.tmp.$$"
    write_through "$hy.tmp.$$" "$hy"
    say "cleaned: $hy"
  fi
elif [ -f "$hy" ] && grep -q 'agenttower-hook' "$hy"; then
  say "NOTE: $hy has agenttower hooks with no marker block - remove them by hand" >&2
fi
if command -v hermes >/dev/null 2>&1; then
  say "  Hermes keeps its own approval record. Revoke it with:"
  say "    hermes hooks revoke '$HOME_DIR/bin/agenttower-hook hermes'"
fi

# --- SwiftBar plugin + login item ------------------------------------------
plugdir="${AGENTTOWER_PLUGIN_DIR:-$(defaults read com.ameba.SwiftBar PluginDirectory 2>/dev/null || true)}"

# Prefer the path install.sh recorded. Without a manifest (an older install),
# fall back to the two places it could be - deduplicated, because restoring a
# displaced plugin and then deleting it again on a second pass loses the file.
CLEARED=""
if [ -s "$HOME_DIR/.installed-plugin" ]; then
  plug_a=$(cat "$HOME_DIR/.installed-plugin"); plug_b=""
else
  plug_a="$plugdir/agenttower.2s.sh"; plug_b="$HOME_DIR/plugins/agenttower.2s.sh"
  { [ -z "$plugdir" ] || [ "$plug_b" = "$plug_a" ]; } && plug_b=""
fi

# tracked source in ANY checkout, not only the one we are running from
in_checkout() { [ -n "$1" ] && [ -e "$1/../.git" ] && [ -f "$1/../bin/agenttower-hook" ]; }

remove_ours() {
  p="$1"
  [ -n "$p" ] && [ -e "$p" ] || return 0
  # An old installer may have pointed SwiftBar at a checkout. That file is
  # tracked source, not an installed copy - never delete it.
  if in_checkout "$(dirname "$p")"; then
    say "kept: $p (that is a checkout's source file)"
    say "      SwiftBar still reads it - change its PluginDirectory to stop that."
    return 0
  fi
  # the name is not proof of ownership: only remove a file that is our plugin
  if ! grep -q 'xbar.title>agenttower<' "$p" 2>/dev/null; then
    say "kept: $p (not an agenttower plugin)"
    return 0
  fi
  if [ -n "$DRY" ]; then say "would remove $p"; else rm -f "$p"; say "removed: $p"; fi
  CLEARED="$p"
}
remove_ours "$plug_a"
remove_ours "$plug_b"

# Put back a plugin we displaced - after every removal, into the path we cleared.
if [ -s "$HOME_DIR/.replaced-plugin" ] && [ -n "$CLEARED" ]; then
  orig=$(cat "$HOME_DIR/.replaced-plugin")
  if [ -f "$orig" ]; then
    if [ -n "$DRY" ]; then
      say "would restore your original plugin to $CLEARED"
    else
      cp "$orig" "$CLEARED" && chmod +x "$CLEARED" && say "restored your original $CLEARED"
      rm -f "$HOME_DIR/.replaced-plugin"
    fi
  fi
fi
if [ "$plugdir" = "$HOME_DIR/plugins" ]; then
  say "NOTE: SwiftBar's PluginDirectory still points at $plugdir (now empty)."
  say "      Change it in SwiftBar's preferences if you want a different one."
fi

# Only remove the login item if install.sh is the one that created it - the
# user may have had SwiftBar launching at login long before agenttower existed.
if [ ! -f "$HOME_DIR/.owns-login-item" ]; then
  say "kept: SwiftBar login item (it was not created by agenttower)"
elif [ -z "${AGENTTOWER_NO_GUI:-}" ] &&
   osascript -e 'tell application "System Events" to get the name of every login item' 2>/dev/null | grep -q SwiftBar; then
  if [ -n "$DRY" ]; then
    say "would remove the SwiftBar login item"
  else
    if osascript -e 'tell application "System Events" to delete login item "SwiftBar"' >/dev/null 2>&1; then
      say "removed: SwiftBar login item"
      rm -f "$HOME_DIR/.owns-login-item"
    else
      # keep the ownership marker so a later run can retry this
      say "NOTE: could not remove the SwiftBar login item (System Events" >&2
      say "      permission?). Remove it in System Settings, or re-run this." >&2
    fi
  fi
else
  say "NOTE: agenttower added a SwiftBar login item but could not verify it now." >&2
  say "      Remove it in System Settings > General > Login Items." >&2
fi

# --- our own files ----------------------------------------------------------
if [ -n "$DRY" ]; then
  say "would remove $HOME_DIR/bin and $HOME_DIR/sessions (backups kept)"
  say ""; say "Dry run: nothing was changed."
  exit 0
fi
rm -rf "$HOME_DIR/bin" "$HOME_DIR/sessions"
rm -f "$HOME_DIR/.installed-plugin"   # .owns-login-item persists if removal failed
say "removed: $HOME_DIR/{bin,sessions}"

say ""
say "Done. Left in place on purpose:"
say "  - $HOME_DIR/backups (your pre-install configs)"
say "  - SwiftBar itself (brew uninstall --cask swiftbar to remove it)"
say "  - SwiftBar's own preferences (PluginDirectory, MakePluginExecutable)"
[ -f "$HOME_DIR/.owns-login-item" ] &&
  say "  - a SwiftBar login item we could not remove - do it in System Settings"
say "Restart your agent sessions to stop them running the hook."
