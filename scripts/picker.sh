#!/usr/bin/env bash
# Interactive picker for running opencode sessions.
#
#   picker.sh           fzf picker; on enter, switches the parent client to the
#                       chosen session's origin window and resumes it in the popup.
#   picker.sh --list    print the rows only (used by fzf's ctrl-x reload).
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=helpers.sh
. "$DIR/helpers.sh"

prefix="$(get_tmux_option @opencode_session_prefix 'opencode-')"

emit_rows() {
  local now s state at path icon rank ago seen unread err
  now=$(date +%s)

  # Status + last-updated come from the opencode server API.
  local status_output
  status_output=$("$DIR/opencode-status.sh" --list 2>/dev/null)

  tmux list-sessions -F '#{session_name}' 2>/dev/null | grep "^${prefix}" | while IFS= read -r s; do
    state=$(printf '%s' "$status_output" | awk -v session="$s" -F'\t' '$1 == session {print $2}')
    [ -z "$state" ] && state="unknown"
    at=$(printf '%s' "$status_output" | awk -v session="$s" -F'\t' '$1 == session {print $4}')
    err=$(printf '%s' "$status_output" | awk -v session="$s" -F'\t' '$1 == session {print $5}')
    path=$(tmux display-message -p -t "$s" '#{pane_current_path}' 2>/dev/null)
    # Unread = idle, and updated after the last time the user viewed it.
    # No @opencode_seen yet means "never tracked", treated as read.
    seen=$(tmux show-option -qv -t "$s" @opencode_seen 2>/dev/null)
    # A failure the user already viewed (in the TUI, or here) is plain idle.
    if [ "$state" = error ] && [[ "$at" =~ ^[0-9]{1,15}$ ]] && [[ "$seen" =~ ^[0-9]{1,15}$ ]] && ((10#$seen >= 10#$at)); then
      state=idle
    fi
    unread=0
    if [ "$state" = idle ] && [[ "$at" =~ ^[0-9]{1,15}$ ]] && [[ "$seen" =~ ^[0-9]{1,15}$ ]] && ((10#$at > 10#$seen)); then
      unread=1
    fi
    case "$state" in
    idle) [ "$unread" = 1 ] && state=unread ;;
    esac
    case "$state" in
    error) icon=$'\033[1;97;41m󰅚 error \033[0m' rank=-1 ;; # white on red - last run failed, not viewed yet
    unread) icon=$'\033[1;38;5;51m󱚟 unread \033[0m' rank=0 ;; # bold cyan - finished, not viewed yet
    busy) icon=$'\033[31m󱚝 \033[0m busy   ' rank=3 ;;     # red    - busy, leave it
    idle) icon=$'\033[32m󱜙 \033[0m idle   ' rank=1 ;;     # green  - no foreground drain
    *) icon=$'\033[90m󱚡 \033[0m   ?    ' rank=2 ;;        # grey   - unknown (server not reachable)
    esac
    # Age = minutes since the session's last activity (time.updated from API).
    if [[ "$at" =~ ^[0-9]{1,15}$ ]]; then ago="$(((now * 1000 - 10#$at) / 60000))m"; else ago='-'; fi
    # rank \t session \t icon \t age \t path \t error   (rank/session hidden via --with-nth)
    [ "$state" = error ] && err=$'\033[31m'"$err"$'\033[0m' || err=''
    printf '%s\t%s\t%s\t%5s\t%s\t%s\n' "$rank" "$s" "$icon" "$ago" "${path/#$HOME/~}" "$err"
    # rank asc (attention-needed floats up), then age asc so the session that
    # finished just now sits at the top of its group. -k4,4n reads the leading
    # number of the age field ("5m" -> 5; "-" -> 0).
  done | sort -t$'\t' -k1,1n -k4,4n
}

[ "${1:-}" = '--list' ] && {
  emit_rows
  exit 0
}

if ! command -v fzf >/dev/null 2>&1; then
  tmux display-message "tmux-ocnest: fzf is required for the picker"
  exit 0
fi

self="${BASH_SOURCE[0]}"
export FZF_DEFAULT_OPTS=''
sel=$(emit_rows | fzf --ansi --delimiter='\t' --with-nth=3,4,5,6 \
  --reverse --cycle --header='Bound conversations · 󰿄 enter: jump · 󰧧 ctrl-x: close TUI ·  ctrl-r: reopen TUI' \
  --preview="tmux capture-pane -ept {2}" --preview-window='bottom,70%' \
  --bind="ctrl-x:execute-silent(tmux kill-session -t {2})+reload($self --list)" \
  --bind="ctrl-r:execute-silent(\"$DIR/restart.sh\" {2})+reload($self --list)")

[ -z "$sel" ] && exit 0
target=$(printf '%s' "$sel" | cut -f2)

# Move the underlying parent client to the session's origin window (best-effort),
# then resume the session in THIS popup over it. Falls back to resuming over the
# current window when origin/parent are unknown.
origin=$(tmux show-options -qv -t "$target" @opencode_origin 2>/dev/null)
parent=$(tmux show-options -gqv @opencode_parent 2>/dev/null)
[ -n "$origin" ] && [ -n "$parent" ] &&
  tmux switch-client -c "$parent" -t "$origin" 2>/dev/null

mark_seen() { tmux set-option -t "$target" @opencode_seen "$(date +%s%3N)" 2>/dev/null; }
mark_seen
tmux attach-session -t "$target"
mark_seen
