#!/bin/bash
# agenttower self-check. Runs against an isolated AGENTTOWER_HOME in a temp dir -
# it never touches your real sessions. Exits non-zero on any failure.
#
#   ./test.sh
set -u
cd "$(dirname "$0")"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/agenttower-test.XXXXXX")
export AGENTTOWER_HOME="$TMP/home"
export AGENTTOWER_MUTE=1          # no desk notifications during tests
S="$AGENTTOWER_HOME/sessions"
mkdir -p "$S"
fail=0
skipped=0
FAKE=""

cleanup() {
  if [ -n "$FAKE" ]; then kill "$FAKE" 2>/dev/null; wait "$FAKE" 2>/dev/null; fi
  rm -rf "$TMP"
} 2>/dev/null
trap cleanup EXIT

ck() { if eval "$1"; then :; else echo "FAIL: $2"; fail=1; fi }
skip() { echo "SKIP: $1"; skipped=$((skipped+1)); }

# A process whose command contains "claude", so the plugin's liveness check
# matches it. Gives us a real pid + start time without needing a live agent.
mkdir -p "$TMP/fakebin"
ln -sf /bin/sleep "$TMP/fakebin/claude"
"$TMP/fakebin/claude" 600 &
FAKE=$!
sleep 0.3
ps -p "$FAKE" >/dev/null 2>&1 || { echo "FAIL: could not start the fake agent process"; exit 1; }
PSTART=$(LC_ALL=C ps -o lstart= -p "$FAKE" | awk '{$1=$1; print}')

mk() { # sid ts pid state cwd msg [pstart]
  jq -n --argjson t "$2" --argjson p "$3" --arg sid "$1" --arg st "$4" \
        --arg cwd "$5" --arg msg "$6" --arg ps "${7-$PSTART}" \
    '{sid:$sid,agent:"claude",state:$st,cwd:$cwd,pid:$p,pstart:$ps,ts:$t,msg:$msg}' \
    > "$S/$1.json"
}
NOW=$(date +%s)

echo "== hook: state machine =="
h() { printf '%s' "$1" | ./bin/agenttower-hook "${2:-claude}"; }
h '{"session_id":"h1","hook_event_name":"SessionStart","cwd":"/tmp/p"}'
ck '[ "$(jq -r .state "$S/h1.json")" = idle ]'      "SessionStart is not idle"
ck '[ -n "$(jq -r .pstart "$S/h1.json")" ]'          "hook did not record pstart"
h '{"session_id":"h1","hook_event_name":"Stop"}'
ck '[ "$(jq -r .state "$S/h1.json")" = done ]'      "Stop is not done"
ck '[ "$(jq -r .cwd "$S/h1.json")" = /tmp/p ]'      "cwd was not carried forward"
h '{"session_id":"h1","hook_event_name":"Notification","message":"Claude is waiting for your input"}'
ck '[ "$(jq -r .state "$S/h1.json")" = done ]'      "idle-waiting notification turned it red"
h '{"session_id":"h1","hook_event_name":"Notification","message":"Claude needs your permission to use Bash"}'
ck '[ "$(jq -r .state "$S/h1.json")" = needs_you ]' "permission notification is not needs_you"
h '{"session_id":"h1","hook_event_name":"SessionEnd"}'
ck '[ ! -f "$S/h1.json" ]'                           "SessionEnd left the file behind"

echo "== hook: hermes =="
h '{"session_id":"m1","hook_event_name":"on_session_start","cwd":"/tmp/m"}' hermes
ck '[ "$(jq -r .state "$S/m1.json")" = idle ]'       "hermes start is not idle"
h '{"session_id":"m1","hook_event_name":"pre_llm_call"}' hermes
ck '[ "$(jq -r .state "$S/m1.json")" = running ]'    "hermes pre_llm_call is not running"
h '{"session_id":"m1","hook_event_name":"post_llm_call"}' hermes
ck '[ "$(jq -r .state "$S/m1.json")" = done ]'       "hermes post_llm_call is not done"
h '{"session_id":"m1","hook_event_name":"pre_approval_request","extra":{"command":"rm -rf /tmp/x","surface":"cli"}}' hermes
ck '[ "$(jq -r .state "$S/m1.json")" = needs_you ]'  "hermes approval is not needs_you"
ck '[ "$(jq -r .msg "$S/m1.json")" = "rm -rf /tmp/x" ]' "hermes approval command not captured"
h '{"session_id":"m2","hook_event_name":"on_session_start","cwd":"/tmp/m2"}' hermes
h '{"session_id":"m2","hook_event_name":"pre_approval_request","extra":{"surface":"smart"}}' hermes
ck '[ "$(jq -r .state "$S/m2.json")" = idle ]'       "smart approval escalated to red"
# gateway sessions are filtered at start AND may not be recreated later
h '{"session_id":"m3","hook_event_name":"on_session_start","cwd":"/tmp/m3","extra":{"platform":"slack"}}' hermes
ck '[ ! -f "$S/m3.json" ]'                           "slack session was not filtered"
h '{"session_id":"m3","hook_event_name":"pre_llm_call"}' hermes
ck '[ ! -f "$S/m3.json" ]'                           "platform-less event resurrected a gateway session"
h '{"session_id":"m1","hook_event_name":"on_session_end"}' hermes
ck '[ ! -f "$S/m1.json" ]'                           "hermes session_end left the file behind"

echo "== plugin: render, group, prune =="
rm -f "$S"/*.json
mk p-red   $((NOW-300))  "$FAKE" needs_you "/tmp/proj-red"  "perm needed"
mk p-run   $((NOW-45))   "$FAKE" running   "/tmp/proj-run"  ""
mk p-empty $((NOW-10))   "$FAKE" done      ""               ""
mk p-tie1  $((NOW-500))  "$FAKE" idle      "/tmp/tie-one"   ""
mk p-tie2  $((NOW-500))  "$FAKE" idle      "/tmp/tie-two"   ""
mk p-dead  "$NOW"        99999   running   "/tmp/dead"      ""
mk p-recyc "$NOW"        "$FAKE" running   "/tmp/recycled"  "" "Mon Jan  1 00:00:00 2001"
printf 'not json at all\n' > "$S/p-corrupt.json"

out=$(./plugins/agenttower.2s.sh)
ck 'echo "$out" | head -1 | grep -q "🔴 1"'          "title is not the red count"
ck 'echo "$out" | grep -q "proj-red - needs you"'     "needs_you row missing"
ck 'echo "$out" | grep -q "param2=p-red"'             "row does not pass the session id"
ck '[ -f "$S/p-empty.json" ]'                         "empty-cwd session was pruned"
ck 'echo "$out" | grep -q "? - done"'                 "empty-cwd row not rendered"
ck '[ ! -f "$S/p-dead.json" ]'                        "dead pid was not pruned"
ck '[ ! -f "$S/p-recyc.json" ]'                       "recycled pid (pstart mismatch) was not pruned"
ck '[ -f "$S/p-corrupt.json" ]'                       "unparseable file was DELETED instead of skipped"
ck 'echo "$out" | grep -A1 "tie-one - idle" | tail -1 | grep -q "/tmp/tie-one"' "tie-one detail misattached"
ck 'echo "$out" | grep -A1 "tie-two - idle" | tail -1 | grep -q "/tmp/tie-two"' "tie-two detail misattached"

echo "== a record the hook just wrote must survive the menu's own check =="
# guards the class of bug where the two sides spell the process start time
# differently (locale, trailing whitespace) and every session looks recycled
rm -f "$S"/*.json
h '{"session_id":"e2e","hook_event_name":"UserPromptSubmit","cwd":"/tmp/e2e"}'
ck '[ -f "$S/e2e.json" ]'                             "hook wrote no record"
./plugins/agenttower.2s.sh >/dev/null 2>&1
ck '[ -f "$S/e2e.json" ]'                             "menu pruned a record the hook had just written"
rm -f "$S"/*.json

echo "== plugin: no jq must not delete state =="
if [ -x /opt/homebrew/bin/jq ] || [ -x /usr/local/bin/jq ]; then
  skip "jq exists in a brew prefix, cannot simulate its absence here"
else
  mk nojq-probe "$NOW" "$FAKE" idle "/tmp/nojq" ""
  before=$(ls "$S"/*.json 2>/dev/null | wc -l | tr -d ' ')
  nojq=$(env -i HOME="$HOME" AGENTTOWER_HOME="$AGENTTOWER_HOME" PATH=/var/empty \
         /bin/bash ./plugins/agenttower.2s.sh 2>&1)
  after=$(ls "$S"/*.json 2>/dev/null | wc -l | tr -d ' ')
  ck '[ "$before" = "$after" ]'                       "missing jq deleted state files ($before -> $after)"
  ck 'echo "$nojq" | grep -qi "jq not found"'         "missing jq did not report itself"
fi

echo "== plugin: injection via newlines =="
rm -f "$S"/*.json
mk p-inj $((NOW-5)) "$FAKE" done "$(printf '/tmp/ok\nBOGUS ROW | href=http://x')" ""
inj=$(./plugins/agenttower.2s.sh)
ck '! echo "$inj" | grep -q "^BOGUS ROW"'             "a newline in cwd forged a menu row"
# and the session must still be listed - a newline must not drop the record
ck 'echo "$inj" | grep -q "param2=p-inj"'             "a newline in cwd dropped the session from the menu"
ck '[ -f "$S/p-inj.json" ]'                           "a newline in cwd got the session pruned"

echo "== switch: acknowledging is per session, not per pid =="
rm -f "$S"/*.json
mk s-a $((NOW-60)) "$FAKE" needs_you "/tmp/a" "x"
mk s-b $((NOW-60)) "$FAKE" needs_you "/tmp/b" "x"
DRYRUN=1 ./bin/agenttower-switch "$FAKE" s-a >/dev/null 2>&1
ck '[ "$(jq -r .state "$S/s-a.json")" = done ]'       "clicked session was not acknowledged"
ck '[ "$(jq -r .state "$S/s-b.json")" = needs_you ]'  "sibling session on the same pid was also cleared"

echo "== switch: survives SwiftBar's stock GUI PATH =="
gui=$(env -i HOME="$HOME" AGENTTOWER_HOME="$AGENTTOWER_HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
      DRYRUN=1 /bin/sh ./bin/agenttower-switch "$FAKE" s-a 2>&1) || true
ck '! echo "$gui" | grep -q "command not found"'      "switch broke under the GUI PATH: $gui"

echo "== installer: dry run changes nothing =="
snap=$(ls -la "$AGENTTOWER_HOME" | md5)
./install.sh --dry-run >/dev/null 2>&1
ck '[ "$snap" = "$(ls -la "$AGENTTOWER_HOME" | md5)" ]' "--dry-run modified the state dir"
ck '[ ! -d "$AGENTTOWER_HOME/bin" ]'                    "--dry-run installed the runtime"

echo "== installer: real install/uninstall round trip (isolated) =="
# AGENTTOWER_NO_GUI keeps this off SwiftBar's real preferences and login items.
export AGENTTOWER_NO_GUI=1 AGENTTOWER_PLUGIN_DIR="$TMP/plugdir"
export CLAUDE_CONFIG_DIR="$TMP/cfg/claude" CODEX_HOME="$TMP/cfg/codex" HERMES_HOME="$TMP/cfg/hermes"
mkdir -p "$CLAUDE_CONFIG_DIR" "$CODEX_HOME" "$HERMES_HOME"
printf '{"model":"keep-me","hooks":{"Stop":[{"hooks":[{"type":"command","command":"user-thing.sh"}]}]}}\n' \
  > "$CLAUDE_CONFIG_DIR/settings.json"
printf 'model: x\n' > "$HERMES_HOME/config.yaml"
./install.sh >/dev/null 2>&1
ck '[ -x "$AGENTTOWER_HOME/bin/agenttower-hook" ]'        "runtime was not installed"
ck '[ -f "$TMP/plugdir/agenttower.2s.sh" ]'             "plugin was not installed"
ck 'grep -q agenttower-hook "$CLAUDE_CONFIG_DIR/settings.json"' "claude hooks not written"
ck '[ "$(jq -r .model "$CLAUDE_CONFIG_DIR/settings.json")" = keep-me ]' "installer clobbered unrelated settings"
ck 'grep -q user-thing.sh "$CLAUDE_CONFIG_DIR/settings.json"' "installer deleted a co-located user hook"
ck 'grep -q "agenttower" "$HERMES_HOME/config.yaml"'    "hermes hooks not appended"
ck '! grep -q agenttower "$HERMES_HOME/shell-hooks-allowlist.json" 2>/dev/null' "installer wrote Hermes consent (must not)"
# the destructive case: plugin dir IS the checkout -> must not delete the source
AGENTTOWER_PLUGIN_DIR="$PWD/plugins" ./install.sh >/dev/null 2>&1 || true
ck '[ -f plugins/agenttower.2s.sh ]'                    "install deleted its own plugin source"
# a login item we did not create must survive uninstall
rm -f "$AGENTTOWER_HOME/.owns-login-item"
AGENTTOWER_PLUGIN_DIR="$TMP/plugdir" ./uninstall.sh 2>&1 | grep -q "not created by agenttower" \
  || { echo "FAIL: uninstall would delete a login item it did not create"; fail=1; }
AGENTTOWER_PLUGIN_DIR="$TMP/plugdir" ./uninstall.sh >/dev/null 2>&1
ck '! grep -q agenttower-hook "$CLAUDE_CONFIG_DIR/settings.json"' "uninstall left claude hooks"
ck 'grep -q user-thing.sh "$CLAUDE_CONFIG_DIR/settings.json"' "uninstall removed a user hook"
ck '[ "$(jq -r .model "$CLAUDE_CONFIG_DIR/settings.json")" = keep-me ]' "uninstall clobbered unrelated settings"
ck '! grep -q agenttower "$HERMES_HOME/config.yaml"'    "uninstall left the hermes block"
ck '[ ! -f "$TMP/plugdir/agenttower.2s.sh" ]'           "uninstall left the plugin"
ck '[ -d "$AGENTTOWER_HOME/backups" ]'                  "uninstall removed the backups"

echo "== configs with unusual but legal hook shapes do not break either script =="
printf '{"hooks":{"Stop":[{"matcher":"x"}],"PreToolUse":[]},"permissions":{"allow":["Bash(agenttower-hook:*)"]}}\n' \
  > "$CLAUDE_CONFIG_DIR/settings.json"
odd=$(./install.sh 2>&1); ock=$?
ck '[ "$ock" = 0 ]'                                   "install failed on a legal-but-odd hooks shape: $odd"
ck 'grep -q agenttower-hook "$CLAUDE_CONFIG_DIR/settings.json"' "install wrote no hook into an odd-shaped config"
ck 'jq -e .permissions "$CLAUDE_CONFIG_DIR/settings.json" >/dev/null' "install dropped unrelated keys"
oun=$(./uninstall.sh 2>&1); ouck=$?
ck '[ "$ouck" = 0 ]'                                  "uninstall failed on a legal-but-odd hooks shape: $oun"
ck 'jq -e .permissions "$CLAUDE_CONFIG_DIR/settings.json" >/dev/null' "uninstall dropped unrelated keys"
printf '{"model":"keep-me","hooks":{"Stop":[{"hooks":[{"type":"command","command":"user-thing.sh"}]}]}}\n' \
  > "$CLAUDE_CONFIG_DIR/settings.json"
./install.sh >/dev/null 2>&1

echo "== installer: upgrading from hooks that pointed into a checkout =="
printf 'model: x\nhooks:\n  on_session_start:\n    - command: "/old/checkout/bin/agenttower-hook hermes"\n      timeout: 5\n' \
  > "$HERMES_HOME/config.yaml"
up=$(./install.sh 2>&1)
ck '! grep -q /old/checkout "$HERMES_HOME/config.yaml"'  "legacy hermes hook path was not migrated"
ck 'grep -q "$AGENTTOWER_HOME/bin/agenttower-hook hermes" "$HERMES_HOME/config.yaml"' "hermes hook not repointed at the runtime"
ck 'echo "$up" | grep -q "unmarked"'                     "migration did not warn that the old block is unmarked"
# a second run must be a no-op, not a second repoint
again=$(./install.sh 2>&1)
ck 'echo "$again" | grep -q "already"'                   "install is not idempotent after migration"
ck '[ "$(grep -c agenttower-hook "$HERMES_HOME/config.yaml")" = 1 ]' "migration duplicated the hook entry"
un=$(AGENTTOWER_PLUGIN_DIR="$TMP/plugdir" ./uninstall.sh 2>&1)
ck 'echo "$un" | grep -q "remove them by hand"'          "uninstall did not flag the unmarked legacy block"
# neither script may delete the tracked plugin source, whatever the plugin dir
AGENTTOWER_PLUGIN_DIR="$PWD/plugins" ./uninstall.sh >/dev/null 2>&1 || true
ck '[ -f plugins/agenttower.2s.sh ]'                       "uninstall deleted the checkout's plugin source"

echo "== a config that cannot be written must abort, not report success =="
chmod 444 "$CLAUDE_CONFIG_DIR/settings.json"
ro=$(./install.sh 2>&1); rc=$?
chmod 644 "$CLAUDE_CONFIG_DIR/settings.json"
ck '[ "$rc" != 0 ]'                                      "install reported success despite an unwritable config"
ck 'echo "$ro" | grep -qi "FAILED writing"'              "install did not say which file it could not write"
# uninstall only writes a config that actually holds our hooks, so install first
./install.sh >/dev/null 2>&1
ck 'grep -q agenttower-hook "$CLAUDE_CONFIG_DIR/settings.json"' "setup for the uninstall case failed"
chmod 444 "$CLAUDE_CONFIG_DIR/settings.json"
ro2=$(./uninstall.sh 2>&1); rc2=$?
chmod 644 "$CLAUDE_CONFIG_DIR/settings.json"
ck '[ "$rc2" != 0 ]'                                     "uninstall reported success despite an unwritable config"
ck 'echo "$ro2" | grep -qi "FAILED writing"'             "uninstall did not say which file it could not write"
ck '[ -x "$AGENTTOWER_HOME/bin/agenttower-hook" ]'           "uninstall deleted the runtime after failing to clean a config"
ck 'grep -q agenttower-hook "$CLAUDE_CONFIG_DIR/settings.json"' "hooks vanished from an unwritable config"
# re-running in the same second after that failure must still work: the backup
# of a read-only config is read-only too, and a colliding name used to abort
ck './install.sh >/dev/null 2>&1'                        "install failed when re-run immediately after a read-only abort"
./uninstall.sh >/dev/null 2>&1; ./install.sh >/dev/null 2>&1

echo "== legacy hermes migration survives spaces in the old path =="
printf 'model: x\nhooks:\n  on_session_start:\n    - command: "/Users/me/My Projects/agenttower/bin/agenttower-hook hermes"\n      timeout: 5\n' \
  > "$HERMES_HOME/config.yaml"
./install.sh >/dev/null 2>&1
ck '! grep -q "My Projects" "$HERMES_HOME/config.yaml"'  "a spaced legacy path was left behind"
ck '[ "$(grep -c "command: \"$AGENTTOWER_HOME/bin/agenttower-hook hermes\"" "$HERMES_HOME/config.yaml")" = 1 ]' \
   "spaced legacy path did not migrate to exactly one clean command"

echo "== neither script writes into or deletes from a foreign checkout =="
# a second clone, complete with the marker files that identify a checkout
mkdir -p "$TMP/otherclone/plugins" "$TMP/otherclone/bin"
touch "$TMP/otherclone/.git"
printf '#!/bin/sh\n' > "$TMP/otherclone/bin/agenttower-hook"
printf '#!/bin/bash\n# <xbar.title>agenttower</xbar.title>\necho CHECKOUT_B_SOURCE\n' \
  > "$TMP/otherclone/plugins/agenttower.2s.sh"
oc=$(AGENTTOWER_PLUGIN_DIR="$TMP/otherclone/plugins" ./install.sh 2>&1)
ck 'grep -q CHECKOUT_B_SOURCE "$TMP/otherclone/plugins/agenttower.2s.sh"' "install overwrote another checkout's source"
ck 'echo "$oc" | grep -q "moving it to"'                 "install did not migrate off the checkout dir"
printf '%s\n' "$TMP/otherclone/plugins/agenttower.2s.sh" > "$AGENTTOWER_HOME/.installed-plugin"
AGENTTOWER_PLUGIN_DIR="$TMP/otherclone/plugins" ./uninstall.sh >/dev/null 2>&1
ck 'grep -q CHECKOUT_B_SOURCE "$TMP/otherclone/plugins/agenttower.2s.sh"' "uninstall deleted another checkout's source"
rm -f "$AGENTTOWER_HOME/.installed-plugin"

echo "== an upgrade must not claim our own old plugin as the user's =="
rm -rf "$TMP/plug4"; mkdir -p "$TMP/plug4"
printf '#!/bin/bash\n# <xbar.title>agenttower</xbar.title>\necho OLD_AGENTTOWER\n' > "$TMP/plug4/agenttower.2s.sh"
AGENTTOWER_PLUGIN_DIR="$TMP/plug4" ./install.sh >/dev/null 2>&1
ck '[ ! -f "$AGENTTOWER_HOME/.replaced-plugin" ]'          "upgrade recorded our own old plugin as the user's file"
AGENTTOWER_PLUGIN_DIR="$TMP/plug4" ./uninstall.sh >/dev/null 2>&1
ck '! grep -q OLD_AGENTTOWER "$TMP/plug4/agenttower.2s.sh" 2>/dev/null' "uninstall restored a stale agenttower version"

echo "== config file reaches processes with no shell environment =="
printf 'AGENTTOWER_TERMINAL=TestTerm\n' > "$AGENTTOWER_HOME/config"
cfg=$(env -i HOME="$HOME" AGENTTOWER_HOME="$AGENTTOWER_HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
      DRYRUN=1 /bin/sh ./bin/agenttower-switch 99999 nosuch 2>&1) || true
ck 'echo "$cfg" | grep -q TestTerm'                      "config file did not set the terminal"
rm -f "$AGENTTOWER_HOME/config"

echo "== uninstall restores a plugin it displaced =="
mkdir -p "$TMP/plug2"
printf '#!/bin/bash\necho SOMEONE_ELSES_PLUGIN\n' > "$TMP/plug2/agenttower.2s.sh"
AGENTTOWER_PLUGIN_DIR="$TMP/plug2" ./install.sh >/dev/null 2>&1
ck 'grep -q agenttower "$TMP/plug2/agenttower.2s.sh"'        "our plugin was not installed over theirs"
AGENTTOWER_PLUGIN_DIR="$TMP/plug2" ./uninstall.sh >/dev/null 2>&1
ck 'grep -q SOMEONE_ELSES_PLUGIN "$TMP/plug2/agenttower.2s.sh"' "uninstall did not restore the displaced plugin"

echo "== uninstall touches nothing it does not own =="
# a same-named plugin belonging to someone else, with no agenttower install
rm -f "$AGENTTOWER_HOME/.installed-plugin" "$AGENTTOWER_HOME/.replaced-plugin"
mkdir -p "$TMP/plug3"
printf '#!/bin/bash\n# <xbar.title>somebody-else</xbar.title>\necho NOT_OURS\n' > "$TMP/plug3/agenttower.2s.sh"
AGENTTOWER_PLUGIN_DIR="$TMP/plug3" ./uninstall.sh >/dev/null 2>&1
ck 'grep -q NOT_OURS "$TMP/plug3/agenttower.2s.sh"'        "uninstall deleted a same-named plugin it did not install"
# displaced-plugin restore must survive when both candidate paths are identical
rm -rf "$AGENTTOWER_HOME/plugins"; mkdir -p "$AGENTTOWER_HOME/plugins"
printf '#!/bin/bash\necho ORIGINAL_IN_DEFAULT_DIR\n' > "$AGENTTOWER_HOME/plugins/agenttower.2s.sh"
AGENTTOWER_PLUGIN_DIR="$AGENTTOWER_HOME/plugins" ./install.sh >/dev/null 2>&1
rm -f "$AGENTTOWER_HOME/.installed-plugin"   # force the legacy two-candidate path
AGENTTOWER_PLUGIN_DIR="$AGENTTOWER_HOME/plugins" ./uninstall.sh >/dev/null 2>&1
ck 'grep -q ORIGINAL_IN_DEFAULT_DIR "$AGENTTOWER_HOME/plugins/agenttower.2s.sh"' "restored plugin was deleted by a second pass"

echo
if [ "$fail" -eq 0 ]; then
  if [ "$skipped" -gt 0 ]; then echo "PASS ($skipped skipped)"; else echo PASS; fi
else
  echo "FAILED"
fi
exit $fail
