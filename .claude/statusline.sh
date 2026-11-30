#!/usr/bin/env bash
# Claude Code status line: model | repo:branch | ctx left | 5h left (reset) | 7d left | cost
#
# Runs on every repaint, so it spawns as little as possible: one jq, one git, each under a
# `timeout` watchdog. On Windows a killed repaint orphans its children (no process groups),
# and an orphan sits in the project dir pinning it: can't rename or delete the folder.
# Two jq's from 2026-11-23 held a repo for a week. timeout outlives a killed parent and
# still reaps its child (tested: parent bash taskkill'd, child gone within the timeout).
IFS= read -r -d '' in

# The scoop shim is a launcher that spawns the real exe: two processes per call, and killing
# the shim orphans the child. Use the real one when it's there (Linux box: plain jq).
JQ=jq; [ -x "$HOME/scoop/apps/jq/current/jq.exe" ] && JQ="$HOME/scoop/apps/jq/current/jq.exe"
t() { if command -v timeout >/dev/null; then timeout 2 "$@"; else "$@"; fi; }

# \x1f, not tab: read collapses runs of whitespace IFS, so an empty field would shift the rest.
IFS=$'\x1f' read -r model dir cur ctx h5 h5r d7 cost < <(t "$JQ" -j '
  [.model.display_name, (.workspace.project_dir // .cwd), .workspace.current_dir,
   .context_window.remaining_percentage, .rate_limits.five_hour.used_percentage,
   .rate_limits.five_hour.resets_at, .rate_limits.seven_day.used_percentage, .cost.total_cost_usd]
  | map(. // "" | tostring) | join("\u001f")' <<<"$in")
plan=""

# GLM mode: claude talking to z.ai, not Anthropic. Anthropic's rate_limits block
# is absent, so pull the plan's own quota from z.ai's (undocumented) endpoint the
# ZCode GUI uses: GET /api/monitor/usage/quota/limit, Authorization = raw key, no Bearer.
# limits[] entries: unit 3/number 5 = 5h window, unit 6/number 1 = weekly. percentage
# is % used, nextResetTime is ms. Shape reverse-engineered 2026-10, expect drift.
if [ -z "$h5" ] && { [[ "$ANTHROPIC_BASE_URL" == *z.ai* ]] || [[ "$model" == *[Gg][Ll][Mm]* ]]; }; then
  key="${ZAI_API_KEY:-$ANTHROPIC_AUTH_TOKEN}"
  cache="$HOME/.cache/glm-quota.json"
  if [ -n "$key" ]; then
    mkdir -p "$HOME/.cache" 2>/dev/null
    mtime=$(stat -c %Y "$cache" 2>/dev/null || echo 0)
    # Refresh in the background past the TTL. The statusline repaints on every
    # keystroke; a blocking curl would stutter the prompt. This paint uses the
    # cache as-is (maybe stale, maybe absent); the next one picks up fresh data.
    if [ $(( EPOCHSECONDS - mtime )) -gt 60 ]; then
      ( curl -s -m 8 -H "Authorization: $key" -H "Accept: application/json" \
          "https://api.z.ai/api/monitor/usage/quota/limit" -o "$cache.tmp" 2>/dev/null \
          && mv -f "$cache.tmp" "$cache" 2>/dev/null ) >/dev/null 2>&1 &
      disown 2>/dev/null
    fi
    if [ -s "$cache" ]; then
      read -r h5 h5r d7 plan < <(t "$JQ" -j '
        (.data.limits // []) as $l
        | ($l[] | select(.unit==3) | .percentage) as $fh
        | ($l[] | select(.unit==3) | .nextResetTime) as $fr
        | ($l[] | select(.unit==6) | .percentage) as $wk
        | "\($fh // "") \(($fr // 0)/1000 | floor) \($wk // "") \(.data.level // "")"
      ' "$cache" 2>/dev/null)
      [ "$h5r" = "0" ] && h5r=""
    fi
  fi
fi

R=$'\e[0m'; DIM=$'\e[2m'; C=$'\e[36m'; M=$'\e[35m'
# green >50, yellow >20, red otherwise (input is "% left")
col() { local v=${1%.*}; if [ "$v" -gt 50 ]; then printf '\e[32m'; elif [ "$v" -gt 20 ]; then printf '\e[33m'; else printf '\e[31m'; fi; }

out="${M}${model}${R}"

dir=${dir//\\//}; cur=${cur//\\//}
repo=${dir:-$PWD}; repo=${repo%/}; repo=${repo##*/}

# One git call for branch + dirty. --no-optional-locks: a background status must not take
# index.lock, or it races your own git commands ("index.lock exists") and, if killed
# mid-refresh, leaves a stale one behind.
branch=""; oid=""; dirty=""
while IFS= read -r l; do
  case $l in
    '# branch.head '*) branch=${l#'# branch.head '} ;;
    '# branch.oid '*) oid=${l#'# branch.oid '} ;;
    '#'*|'') ;;
    *) dirty=1; break ;;
  esac
done < <(t git --no-optional-locks -C "${cur:-$dir}" status --porcelain=v2 --branch 2>/dev/null)
[ "$branch" = "(detached)" ] && branch=${oid:0:7}

if [ -n "$branch" ]; then
  out+=" ${DIM}|${R} ${C}${repo}${R}:${branch}${dirty:+*}"
else
  out+=" ${DIM}|${R} ${C}${repo}${R}"
fi

[ -n "$ctx" ] && out+=" ${DIM}|${R} ctx $(col "$ctx")${ctx%.*}%${R}"

if [ -n "$h5" ]; then
  left=$((100 - ${h5%.*}))
  rs=""
  if [ -n "$h5r" ]; then
    s=$(( h5r - EPOCHSECONDS )); [ "$s" -lt 0 ] && s=0
    rs=" ${DIM}↻$((s/3600))h$(( (s%3600)/60 ))m${R}"
  fi
  out+=" ${DIM}|${R} 5h $(col "$left")${left}%${R}${rs}"
fi
if [ -n "$d7" ]; then
  left=$((100 - ${d7%.*}))
  out+=" ${DIM}|${R} 7d $(col "$left")${left}%${R}"
fi

# Anthropic cost estimate is meaningless on z.ai; show the plan tier instead.
if [ -n "$plan" ]; then
  out+=" ${DIM}| ${plan}${R}"
elif [ -n "$cost" ]; then
  out+=" ${DIM}| \$$(printf '%.2f' "$cost")${R}"
fi

printf '%s' "$out"
