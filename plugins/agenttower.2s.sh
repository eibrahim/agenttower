#!/bin/bash
# <xbar.title>agenttower</xbar.title>
# <xbar.desc>Local Claude Code / Codex / Hermes sessions and who needs you</xbar.desc>
# <swiftbar.hideAbout>true</swiftbar.hideAbout>
# <swiftbar.hideRunInTerminal>true</swiftbar.hideRunInTerminal>
# <swiftbar.hideLastUpdated>true</swiftbar.hideLastUpdated>
# <swiftbar.hideDisablePlugin>true</swiftbar.hideDisablePlugin>

# SwiftBar spawns plugins with the stock GUI PATH, which lacks Homebrew.
# Without this, jq is invisible wherever macOS does not ship it (< 15).
PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

HOME_DIR="${AGENTTOWER_HOME:-$HOME/.agenttower}"
DIR="$HOME_DIR/sessions"
# installed runtime, not the checkout: a moved or renamed clone (or this file
# being a symlink in someone else's plugin dir) must not break every click
SWITCH="$HOME_DIR/bin/agenttower-switch"

# No jq means no readable state. Say so and touch nothing - pruning here
# would delete every session file on the assumption they were corrupt.
if ! command -v jq >/dev/null 2>&1; then
  echo "⚠️"; echo "---"; echo "jq not found - install it: brew install jq | color=red"
  exit 0
fi

now=$(date +%s)
boot=$(sysctl -n kern.boottime 2>/dev/null | awk -F'[ ,]+' '{print $4}')

n_needs=0 n_done=0 n_run=0 n_idle=0
rows=""
idx=0

# strip | and newlines: either would forge extra menu rows
clean() { printf '%s' "$1" | tr -d '|\n\r'; }

# orphaned atomic-write temps (hook killed mid-write, e.g. at shutdown).
# 5-minute floor so a concurrent hook's in-flight temp is never touched.
find "$DIR" -name '*.json.tmp.*' -mmin +5 -delete 2>/dev/null

# Pass 1: parse every record. @sh-quoted eval survives empty fields (tab-IFS
# read collapses them under /bin/bash 3.2) and shell metachars in values. A
# file we cannot parse is skipped, never deleted - the fault may be ours.
# Parallel arrays, not a joined string: a cwd or msg may legally contain a
# newline, and any line-delimited framing would split such a record in half.
nrec=0
pidlist=""
for f in "$DIR"/*.json; do
  [ -e "$f" ] || continue
  line=$(jq -r '@sh "sid=\(.sid) agent=\(.agent) state=\(.state) cwd=\(.cwd) pid=\(.pid|tostring) ts=\(.ts|tostring) msg=\(.msg) pstart=\(.pstart // "")"' "$f" 2>/dev/null) || continue
  [ -n "$line" ] || continue
  rec_f[$nrec]="$f"
  rec_l[$nrec]="$line"
  nrec=$((nrec + 1))
  pid=$(expr "$line" : ".*pid='\([0-9]*\)'") || pid=""
  [ -n "$pid" ] && pidlist="$pidlist,$pid"
done

# Pass 2: ONE ps for exactly those pids, indexed into ps_<pid> variables so a
# lookup costs no forks at all. LC_ALL=C matches the hook's spelling of lstart
# (see agenttower-hook); under it lstart is always five whitespace-separated
# tokens. Single quotes are stripped from the command so the eval stays safe.
if [ -n "$pidlist" ]; then
  eval "$(LC_ALL=C ps -o pid=,lstart=,tty=,command= -p "${pidlist#,}" 2>/dev/null | awk '{
    ls=$2" "$3" "$4" "$5" "$6; t=$7; c="";
    for (i = 8; i <= NF; i++) c = c (i > 8 ? " " : "") $i;
    gsub(/\047/, "", c);
    printf "ps_%s=%c%s\037%s\037%s%c\n", $1, 39, ls, t, c, 39 }')"
fi

i=0
while [ "$i" -lt "$nrec" ]; do
  f="${rec_f[$i]}"
  i=$((i + 1))
  sid="" agent="" state="" cwd="" pid="" ts="" msg="" pstart=""
  eval "${rec_l[$((i - 1))]}"
  case "$pid$ts" in *[!0-9]*|"") continue;; esac
  eval "info=\${ps_$pid:-}"
  if [ -z "$info" ]; then rm -f "$f"; continue; fi   # process is gone
  now_pstart="${info%%$'\037'*}"
  rest="${info#*$'\037'}"
  ptty="${rest%%$'\037'*}"
  pcmd="${rest#*$'\037'}"
  # recycled-pid guard: compare the recorded process start time. Records
  # written before pstart existed fall back to the coarser pre-boot check.
  if [ -n "$pstart" ]; then
    [ "$now_pstart" = "$pstart" ] && stale="" || stale=1
  else
    { [ -n "$boot" ] && [ "$ts" -lt "$boot" ]; } && stale=1 || stale=""
  fi
  if ! printf '%s' "$pcmd" | grep -q "$agent" || [ -n "$stale" ]; then
    rm -f "$f"; continue
  fi

  # no terminal behind it? badge it and demote it below terminal sessions
  host="" grp=0
  if [ "$ptty" = "??" ]; then
    case "$pcmd" in
      *"Application Support/Claude"*|*Claude.app*) host=" · desktop"; grp=1 ;;
      *ChatGPT.app*)                               host=" · desktop"; grp=1 ;;
      *)                                           host=" · bg";      grp=2 ;;
    esac
  fi

  case "$state" in
    needs_you) rank=0; icon="🔴"; label="needs you"; n_needs=$((n_needs+1)) ;;
    done)      rank=1; icon="🟢"; label="done";      n_done=$((n_done+1)) ;;
    running)   rank=2; icon="🔵"; label="running";   n_run=$((n_run+1)) ;;
    *)         rank=3; icon="⚪"; label="idle";      n_idle=$((n_idle+1)) ;;
  esac

  case "$agent" in
    claude) aicon="✴️" ;;
    codex)  aicon="🌀" ;;
    hermes) aicon="🪽" ;;
    *)      aicon="🤖" ;;
  esac

  age=$((now - ts))
  if   [ "$age" -lt 60 ];   then agestr="${age}s"
  elif [ "$age" -lt 3600 ]; then agestr="$((age/60))m"
  else                           agestr="$((age/3600))h"; fi

  name=$(clean "$(basename "${cwd:-?}")")
  cwd_disp=$(clean "${cwd:-?}")
  msg=$(clean "$(printf '%.80s' "$msg")")
  idx=$((idx+1))
  # sort key: group (terminal/desktop/bg), rank, recency, per-session idx, sub-row
  key="$grp $rank $((2000000000 - ts)) $idx"
  rows+="$key 0 $icon $aicon $name - $label · ${agestr}$host | bash=$SWITCH param1=$pid param2=$sid terminal=false refresh=false
$key 1 -- $agent · $cwd_disp | size=11
"
  [ -n "$msg" ] && rows+="$key 2 -- $msg | size=11
"
done

total=$((n_needs + n_done + n_run + n_idle))
if   [ "$n_needs" -gt 0 ]; then echo "🔴 $n_needs"
elif [ "$n_run" -gt 0 ];   then echo "🔵 $n_run"
elif [ "$n_done" -gt 0 ];  then echo "🟢 $n_done"
else                            echo "⚪"; fi
echo "---"

if [ "$total" -eq 0 ]; then
  echo "No agent sessions"
else
  printf '%s' "$rows" | sort -n -k1,1 -k2,2 -k3,3 -k4,4 -k5,5 | awk '
    { if (prev != "" && $1 != prev) print "---"
      prev = $1
      for (i = 0; i < 5; i++) sub(/^[^ ]* /, "")
      print }'
fi

echo "---"
echo "Open state folder | bash=/usr/bin/open param1=$DIR terminal=false refresh=false"
