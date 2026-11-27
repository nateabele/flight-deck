#!/bin/bash
# Flight Deck's claude status line: records the account's rate-limit windows for Flight
# Control's usage meter (L3-U) and the conversation's context-window fill for the phone, then
# runs the user's own status line unchanged.
#
# Flight Deck installs this per claude tab with `--settings '{"statusLine":…}'`. Claude Code
# hands a status line command a JSON object on stdin that carries `.rate_limits.<window>`
# (`used_percentage`, `resets_at` in epoch seconds); no hook payload carries them. So this
# script is both the meter's only source for an interactive tab and the thing that draws the
# user's status line, and the second job must never suffer for the first:
#
# - The user's command (FLIGHT_DECK_USER_STATUSLINE, resolved by Flight Deck from the user's
#   effective claude settings at launch) gets the same stdin, and its output reaches claude
#   untouched. No command means no status line text, which is what claude shows without one.
# - The usage write runs in the background, in parallel with the user's command, so it adds
#   no latency unless the user's command is faster than it (~40 ms of plutil calls).
# - No jq: it is not on every Mac, and a missing jq would cost the meter silently. plutil is.
#   Not python3 either: on a Mac without the developer tools /usr/bin/python3 is a stub that
#   opens an install dialog, and a status line runs every 30 s.
# - Every path exits 0.
#
# The usage file is the shape the retired usage mod wrote (`ModUsageFile`, v1), at
# <FLIGHT_DECK_USAGE_DIR>/<tab or claude session id>.json, written to a temp file and renamed
# so Flight Deck never reads a torn file. No FLIGHT_DECK_USAGE_DIR means no Flight Deck: write
# nothing.
#
# It rewrites the file only when the reading moved: the rate limits, or the token usage of the
# last API call. A status line also runs on a timer (`refreshInterval`) and on UI events, and
# between API calls it re-sends the numbers of the last one. Stamping those with a new readAt
# would make an idle tab's old numbers the account's newest reading — the ledger keeps the
# newest — and hide the real reading of a busy tab on the same account.
#
# Flight Deck puts this path in the settings QUOTED, and must: it lives under
# "Application Support/Flight Deck" (or "/Applications/Flight Deck.app") and claude runs the
# command through a shell, so unquoted it splits at the space and exits 127 — no status line
# and no meter. See record.sh.

input=$(cat; printf x)
input=${input%x}

record_usage() {
  export LC_ALL=C
  local pl=/usr/bin/plutil dir=$FLIGHT_DECK_USAGE_DIR
  local limits last name session tab fp file old kinds kind pct resets at windows sep now tmp home
  local used size context
  # An API-key login has no rate limits; its context fill is still worth recording.
  limits=$(printf '%s' "$input" | $pl -extract rate_limits json -o - - 2>/dev/null) || limits=""

  tab=${FLIGHT_DECK_SESSION_ID:-}
  case "$tab" in *[!A-Za-z0-9-]*) tab="" ;; esac
  session=$(printf '%s' "$input" | $pl -extract session_id raw -o - - 2>/dev/null)
  case "$session" in *[!A-Za-z0-9-]*) session="" ;; esac
  name=${tab:-$session}
  [ -n "$name" ] || return 0
  file="$dir/$name.json"

  last=$(printf '%s' "$input" | $pl -extract context_window.current_usage json -o - - 2>/dev/null)
  fp=$(printf '%s\n%s' "$limits" "$last" | cksum)
  fp=${fp%% *}
  old=$($pl -extract fp raw -o - "$file" 2>/dev/null)
  [ "$old" = "$fp" ] && return 0

  windows="" sep=""
  kinds=""
  [ -n "$limits" ] && kinds=$(printf '%s' "$input" | $pl -extract rate_limits raw -o - - 2>/dev/null)
  for kind in $kinds; do
    case "$kind" in *[!a-z0-9_]*) continue ;; esac
    pct=$(printf '%s' "$limits" | $pl -extract "$kind.used_percentage" raw -o - - 2>/dev/null)
    case "$pct" in '' | *[!0-9.]* | *.*.*) continue ;; esac
    resets=$(printf '%s' "$limits" | $pl -extract "$kind.resets_at" raw -o - - 2>/dev/null)
    resets=${resets%%.*}
    at=null
    case "$resets" in '' | *[!0-9]*) ;; *) at="\"$(date -u -r "$resets" +%Y-%m-%dT%H:%M:%SZ)\"" ;; esac
    windows="$windows$sep{\"kind\":\"$kind\",\"percentUsed\":$pct,\"resetsAt\":$at}"
    sep=","
  done

  # `used_percentage` is null until the conversation's first reply.
  context=null
  used=$(printf '%s' "$input" | $pl -extract context_window.used_percentage raw -o - - 2>/dev/null)
  case "$used" in '' | *[!0-9.]* | *.*.*) ;; *)
    size=$(printf '%s' "$input" | $pl -extract context_window.context_window_size raw -o - - 2>/dev/null)
    case "$size" in '' | *[!0-9]*) size=null ;; esac
    context="{\"usedPercent\":$used,\"windowSize\":$size}"
    ;;
  esac
  [ -n "$windows" ] || [ "$context" != null ] || return 0

  # The login this claude bills, so a second claude left in the tab on another account (a move
  # that missed its daemon) is credited to its own account, not the tab's. Dropped, not escaped,
  # when it holds a character JSON would need escaped: the reader then falls back to the tab.
  home=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
  case "$home" in *'"'* | *'\'* | *[[:cntrl:]]*) home="" ;; esac
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  [ -n "$tab" ] && tab="\"$tab\"" || tab=null
  [ -n "$session" ] && session="\"$session\"" || session=null
  tmp="$dir/.$name.$$.tmp"
  if printf '{"v":1,"tab":%s,"session":%s,"home":"%s","readAt":"%s","fp":"%s","rateLimits":[%s],"context":%s}' \
       "$tab" "$session" "$home" "$now" "$fp" "$windows" "$context" > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$file" 2>/dev/null || rm -f "$tmp"
  else
    rm -f "$tmp"
  fi
  return 0
}

# The tab's live model, effort and fast mode, for the phone's session sheet, in a file of its own
# beside the usage file: <FLIGHT_DECK_USAGE_DIR>/<tab or claude session id>.settings.json. A
# separate file because these change on `/model` and `/effort` while the rate limits do not, and
# re-stamping the usage file then would make an idle tab's old limits the account's newest
# reading (see the header). Claude re-runs the status line within half a second of `/model`,
# `/effort` and a plan-mode toggle (which can change the model), so this file follows them with
# no turn. The permission mode is not on the status line's stdin at all; Flight Deck reads it
# off the screen. Rewritten only when a value moved; a value holding a character JSON would need
# escaped is dropped, not escaped.
record_settings() {
  export LC_ALL=C
  local pl=/usr/bin/plutil dir=$FLIGHT_DECK_USAGE_DIR
  local name tab session file model label effort fast fp old now tmp
  tab=${FLIGHT_DECK_SESSION_ID:-}
  case "$tab" in *[!A-Za-z0-9-]*) tab="" ;; esac
  session=$(printf '%s' "$input" | $pl -extract session_id raw -o - - 2>/dev/null)
  case "$session" in *[!A-Za-z0-9-]*) session="" ;; esac
  name=${tab:-$session}
  [ -n "$name" ] || return 0
  file="$dir/$name.settings.json"

  model=$(printf '%s' "$input" | $pl -extract model.id raw -o - - 2>/dev/null)
  case "$model" in *[!A-Za-z0-9._:/\[\]-]*) model="" ;; esac
  label=$(printf '%s' "$input" | $pl -extract model.display_name raw -o - - 2>/dev/null)
  case "$label" in *'"'* | *'\'* | *[[:cntrl:]]*) label="" ;; esac
  effort=$(printf '%s' "$input" | $pl -extract effort.level raw -o - - 2>/dev/null)
  case "$effort" in *[!a-z]*) effort="" ;; esac
  fast=$(printf '%s' "$input" | $pl -extract fast_mode raw -o - - 2>/dev/null)
  case "$fast" in true | false) ;; *) fast=null ;; esac
  [ -n "$model" ] || [ -n "$effort" ] || return 0

  fp=$(printf '%s\n%s\n%s\n%s' "$model" "$label" "$effort" "$fast" | cksum)
  fp=${fp%% *}
  old=$($pl -extract fp raw -o - "$file" 2>/dev/null)
  [ "$old" = "$fp" ] && return 0

  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  [ -n "$model" ] && model="\"$model\"" || model=null
  [ -n "$label" ] && label="\"$label\"" || label=null
  [ -n "$effort" ] && effort="\"$effort\"" || effort=null
  tmp="$dir/.$name.settings.$$.tmp"
  if printf '{"v":1,"readAt":"%s","fp":"%s","model":%s,"modelName":%s,"effort":%s,"fastMode":%s}' \
       "$now" "$fp" "$model" "$label" "$effort" "$fast" > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$file" 2>/dev/null || rm -f "$tmp"
  else
    rm -f "$tmp"
  fi
  return 0
}

if [ -n "${FLIGHT_DECK_USAGE_DIR:-}" ]; then
  record_usage </dev/null >/dev/null 2>&1 &
  record_settings </dev/null >/dev/null 2>&1 &
fi
if [ -n "${FLIGHT_DECK_USER_STATUSLINE:-}" ]; then
  printf '%s' "$input" | /bin/sh -c "$FLIGHT_DECK_USER_STATUSLINE"
fi
wait
exit 0
