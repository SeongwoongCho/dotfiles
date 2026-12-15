#!/usr/bin/env bash
# Tmux statusbar configuration script
# Displays CPU, RAM, GPU, NPU usage dynamically

set -e
set -o pipefail

cwd="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"

# Background of the second status line (gauges); same as the tab line.
LINE2_BG="#1c1c1c"

main() {
  tmux set-hook -g client-resized "run-shell '~/.tmux/statusbar.tmux'"

  # Left status: background color
  if [[ -z "$PROMPT_HOST_COLOR" ]]; then
      TMUX_STATUS_BG="#0087af"
  elif [[ "$PROMPT_HOST_COLOR" =~ ^\#[0-9A-Za-z]{6}$ ]]; then
      TMUX_STATUS_BG="$PROMPT_HOST_COLOR"
  else
      TMUX_STATUS_BG="colour$PROMPT_HOST_COLOR"
  fi

  # [left status] session name (#S) - dark gray to distinguish from active tab
  tmux set -g status-left "\
#[fg=#ffffff,bg=#444444,bold] #S \
#[fg=#444444,bg=#1c1c1c]\
"

  # [right status]
  local STATUS_RIGHT_LENGTH=80
  if [ $(tmux display-message -p '#{client_width}') -lt 100 ]; then
    STATUS_RIGHT_LENGTH=4
  fi

  tmux set -g status-right-length $STATUS_RIGHT_LENGTH
  tmux set-hook -g client-attached "set -g status-right-length 1; run-shell 'sleep 1.1'; set -g status-right-length $STATUS_RIGHT_LENGTH;"

  # [right status] prefix indicator
  tmux set -g status-right "\
#[fg=#ffffff,bg=#005fd7]#{s/^(.+)$/ \\1 :#{s/root//:client_key_table}}\
#[default]\
"

  local session_name=$(tmux display-message -p '#S')

  # The usage gauges and the clock go on a second status line of their own
  # (below the tabs), so the first line is left to the window tabs.
  local line2=""

  # [second line, left] host, then the active pane's directory and git branch.
  # The pane id is passed (not the path) so that no directory name ever
  # reaches the shell command line.
  local line2_left="\
#[fg=#ffffff,bg=#5f5f87,bold] #h \
#[fg=#d0d0d0,bg=#444444,nobold]  #{=/-50/…:#{s|^$HOME|~|:pane_current_path}} \
#($cwd/statusbar.tmux component-git #{pane_id})\
"

  # [second line] the usage gauges, as ONE job. tmux redraws the whole status
  # whenever a job's output changes, and every redraw restarts all the jobs:
  # one job per gauge meant 2-3 full redraws a second whatever status-interval
  # said, which flickers on terminals that do not paint atomically.
  local gauges="cpu ram"

  # GPU (NVIDIA - only if available)
  if command -v nvidia-smi &> /dev/null && (lsmod 2>/dev/null | grep -q nvidia || nvidia-smi &>/dev/null); then
    gauges+=" gpu"
  fi

  # HPU (Intel Gaudi/Habana - only if available)
  if command -v hl-smi &> /dev/null; then
    gauges+=" hpu"
  fi

  # NPU, and the scheduler pool (free NPUs, running / waiting jobs)
  if command -v npustat &> /dev/null; then
    gauges+=" npu pool"
  fi

  gauges+=" disk"
  line2+="#($cwd/statusbar.tmux component-gauges $gauges)"

  # [second line] datetime
  line2+="\
#[fg=#303030,bg=$LINE2_BG,nobold,nounderscore,noitalics]\
#[fg=#9e9e9e,bg=#303030] %m/%d %H:%M \
"

  tmux set -g status-format[1] "#[fill=$LINE2_BG]#[align=left]$line2_left#[align=right]$line2"

  # Too narrow a client gets the tabs alone (as before, when the gauges were
  # cut off by status-right-length).
  if [ "$STATUS_RIGHT_LENGTH" -gt 4 ]; then
    tmux set -g status 2
  else
    tmux set -g status on
  fi

  # [right status] tmux-continuum save timer
  # This function rewrites status-right from scratch, which is exactly where
  # tmux-continuum installs its periodic save hook -- rebuilding the statusbar
  # therefore deletes the hook and auto-saving dies silently. Re-add it here.
  # The path must match continuum's own interpolation string verbatim, so that
  # continuum sees it as already installed instead of adding a second copy.
  local continuum_save="$HOME/.tmux/plugins/tmux-continuum/scripts/continuum_save.sh"
  if [ -x "$continuum_save" ]; then
    tmux set -ga status-right "#($continuum_save)"
  fi

  # [window] number (#I), window flag (#F), window name (#W, max 20 chars)
  tmux setw -g window-status-format "\
#[fg=#0087af,bg=#1c1c1c] #{?#{m:*M*,#F},#[fg=#121212]#[bg=#5faf5f],}#I#F\
#[fg=#bcbcbc,bg=#1c1c1c] #{=20:window_name}\
#[bg=#1c1c1c] \
"

  # [active window] (window name max 25 chars)
  tmux setw -g window-status-current-format "\
#[fg=#1c1c1c,bg=#0087af,nobold,nounderscore,noitalics]\
#[fg=#5fffff,bg=#0087af] #{?#{m:*M*,#F},#[fg=#121212]#[bg=#5faf5f],}#I#F\
#[fg=#ffffff,bg=#0087af,bold] #{=25:window_name}\
#{?pane_synchronized,#[fg=#d7ff00] (SYNC),} \
#[fg=#0087af,bg=#1c1c1c,nobold,nounderscore,noitalics]\
"
}

# Float comparison "$1 >= $2" (awk: bc is not always installed)
ge() {
  awk -v a="$1" -v b="$2" 'BEGIN { exit !(a >= b) }'
}

# Run "$@" under a time limit where timeout(1) exists (not on stock macOS)
tmo() {
  if command -v timeout &> /dev/null; then
    timeout "$@"
  else
    shift; "$@"
  fi
}

# cached <ttl seconds> <key> <command...>
# Print the command's output, reusing the last one while it is younger than
# ttl. The statusbar redraws every few seconds; this keeps git and the scheduler
# query (a network call) from running that often.
cached() {
  local ttl=$1 key=$2; shift 2
  local dir="${TMPDIR:-/tmp}/tmux-statusbar-$(id -u)"
  local file="$dir/$key"
  mkdir -p -m 700 "$dir"
  local mtime=$(stat -c %Y "$file" 2>/dev/null || stat -f %m "$file" 2>/dev/null || echo 0)
  if [ $(( $(date +%s) - mtime )) -ge "$ttl" ]; then
    if "$@" > "$file.$$" 2>/dev/null; then
      mv -f "$file.$$" "$file"
    else
      rm -f "$file.$$"
      touch "$file"   # failed: keep the old answer, retry after ttl
    fi
  fi
  cat "$file"
}

# "<branch> <dirty: 0|1>" of the repository containing directory $1
git-info() {
  local branch dirty=0
  branch=$(GIT_OPTIONAL_LOCKS=0 tmo 2 git -C "$1" symbolic-ref --quiet --short HEAD 2>/dev/null) \
    || branch=$(GIT_OPTIONAL_LOCKS=0 tmo 2 git -C "$1" rev-parse --short HEAD 2>/dev/null) \
    || return 0   # not a repository: cache the empty answer
  if [ -n "$(GIT_OPTIONAL_LOCKS=0 tmo 2 git -C "$1" status --porcelain 2>/dev/null | head -n 1)" ]; then
    dirty=1
  fi
  echo "$branch $dirty"
}

# Git branch of the pane $1 (a pane id), with a mark when the tree is dirty
component-git() {
  local path branch dirty
  path=$(tmux display-message -p -t "$1" '#{pane_current_path}' 2>/dev/null) || return 0
  [ -d "$path" ] || return 0
  command -v git &> /dev/null || return 0

  local key="git-$(printf '%s' "$path" | cksum | cut -d' ' -f1)"
  read -r branch dirty <<<"$(cached 5 "$key" git-info "$path")" || true
  [ -n "$branch" ] || return 0

  branch=${branch//#/##}   # a '#' would otherwise start a tmux style
  printf "#[fg=#87d787,bg=$LINE2_BG]  %s" "$branch"
  if [ "$dirty" = 1 ]; then printf "#[fg=#d7af00]*"; fi
  printf "#[default]"
}

# Seconds the rendered gauges are reused. One less than status-interval, so
# that each interval tick renders anew while redraws in between (a job's
# output changing, a pane title changing) get the same text back and so do
# not cause yet another redraw.
GAUGE_TTL=4

# render-gauges <name>... : the named gauges, side by side
render-gauges() {
  local gauge
  for gauge in "$@"; do
    if [ "$gauge" = disk ]; then
      # The range makes it a mouse target: tmux.conf binds a double-click on
      # it to edit-disk-paths.
      printf '#[range=user|disk]'
      component-disk || true
      printf '#[norange]'
    else
      "component-$gauge" || true
    fi
  done
}

component-gauges() {
  cached "$GAUGE_TTL" gauges render-gauges "$@"
}

# CPU Usage calculation
cpu-usage() {
  if [ "$(uname)" == "Darwin" ]; then
    top -l 2 -s 1 | grep -E "^CPU" | tail -1 | awk '{ printf "%.1f\n", $3 + $5 }'
  else
    cat <(grep 'cpu ' /proc/stat) <(sleep 1 && grep 'cpu ' /proc/stat) | \
      awk -v RS="" '{printf "%.1f\n", ($13-$2+$15-$4)*100/($13-$2+$15-$4+$16-$5)}'
  fi
}

component-cpu() {
  local cpu_percentage=$(cpu-usage)
  if [ -z "$cpu_percentage" ]; then
    return 1
  fi

  # Color gradient based on usage (red shades)
  local bgcolor fgcolor
  if   ge "$cpu_percentage" 80; then bgcolor='#aa2626'; fgcolor='white';
  elif ge "$cpu_percentage" 60; then bgcolor='#802323'; fgcolor='white';
  elif ge "$cpu_percentage" 40; then bgcolor='#562020'; fgcolor='white';
  elif ge "$cpu_percentage" 20; then bgcolor='#3a1e1e'; fgcolor='white';
  else                               bgcolor='#2c1d1d'; fgcolor='#888888';
  fi

  printf "#[bg=$LINE2_BG,fg=$bgcolor,nobold]"
  printf "#[bg=$bgcolor,fg=$fgcolor]  CPU %2.0f%% #[default]" $cpu_percentage
}

component-ram() {
  local mem_used mem_total mem_percentage

  case $(uname -s) in
    Linux)
      if ! command -v free &> /dev/null; then return 1; fi
      IFS=" " read -r mem_used mem_total mem_percentage <<<"$(free -m | awk '/^Mem/ { print (($3+$5)/1024), ($2/1024), (($3+$5)/$2*100) }')"
    ;;
    Darwin)
      if ! command -v vm_stat &> /dev/null; then return 1; fi
      mem_used=$(vm_stat | grep ' active\|wired ' | sed 's/[^0-9]//g' | paste -sd ' ' - | \
          awk -v pagesize=$(pagesize) '{ printf "%.2f\n", ($1 + $2) * pagesize / 1024^3 }')
      mem_total=$(system_profiler SPHardwareDataType | grep "Memory:" | awk '{ print $2 }')
      mem_percentage=$(echo "$mem_used $mem_total" | awk '{ printf "%.0f", 100 * $1 / $2 }')
    ;;
    *) return 1;;
  esac

  if [ -z "$mem_percentage" ]; then return 1; fi

  # Color gradient (orange shades)
  local bgcolor fgcolor
  if   ge "$mem_percentage" 90; then bgcolor='#e67700'; fgcolor='black';
  elif ge "$mem_percentage" 75; then bgcolor='#B57A0A'; fgcolor='black';
  elif ge "$mem_percentage" 50; then bgcolor='#755515'; fgcolor='white';
  else                               bgcolor='#35301F'; fgcolor='white';
  fi

  printf "#[bg=$bgcolor,fg=$fgcolor]  RAM %.1f/%.0fG #[default]" $mem_used $mem_total
}

component-gpu() {
  local gpu_util gpu_mem_used gpu_mem_total

  # Try nvidia-smi first
  if command -v nvidia-smi &> /dev/null; then
    # utilization: mean over the GPUs; memory: sum over the GPUs, in GiB
    read -r gpu_util gpu_mem_used gpu_mem_total <<<"$(nvidia-smi --query-gpu=utilization.gpu,memory.used,memory.total --format=csv,noheader,nounits 2>/dev/null \
      | awk -F', ' '{s+=$1; u+=$2; t+=$3} END {if (NR>0) print s/NR, u/1024, t/1024}')" || true
  fi

  if [ -z "$gpu_util" ]; then
    return 1
  fi

  # Color gradient (green shades)
  local bgcolor fgcolor
  if   ge "$gpu_util" 90; then bgcolor='#40C057'; fgcolor='black';
  elif ge "$gpu_util" 75; then bgcolor='#3EAE51'; fgcolor='black';
  elif ge "$gpu_util" 50; then bgcolor='#398A44'; fgcolor='black';
  elif ge "$gpu_util" 25; then bgcolor='#356537'; fgcolor='white';
  else                         bgcolor='#30412A'; fgcolor='white';
  fi

  printf "#[bg=$bgcolor,fg=$fgcolor] 󰢮 GPU %3.0f%% %.0f/%.0fG #[default]" "$gpu_util" "$gpu_mem_used" "$gpu_mem_total"
}

component-hpu() {
  local hpu_util

  # Intel Gaudi/Habana HPU via hl-smi
  if command -v hl-smi &> /dev/null; then
    hpu_util=$(hl-smi --query-aip=utilization.aip --format=csv,noheader,nounits 2>/dev/null | awk '{s+=$1} END {if(NR>0) print s/NR}')
  fi

  if [ -z "$hpu_util" ]; then
    return 1
  fi

  # Color gradient (blue shades for HPU)
  local bgcolor fgcolor
  if   ge "$hpu_util" 90; then bgcolor='#1971c2'; fgcolor='white';
  elif ge "$hpu_util" 75; then bgcolor='#1864ab'; fgcolor='white';
  elif ge "$hpu_util" 50; then bgcolor='#1c5a99'; fgcolor='white';
  elif ge "$hpu_util" 25; then bgcolor='#1e4f87'; fgcolor='white';
  else                         bgcolor='#1f4575'; fgcolor='#888888';
  fi

  printf "#[bg=$bgcolor,fg=$fgcolor]  HPU %3.0f%% #[default]" "$hpu_util"
}

component-npu() {
  local npu_util

  # NPU via npustat (custom tool). The rendered table is always colored, so
  # read utilization from --json instead of parsing escape-laden columns.
  if command -v npustat &> /dev/null && command -v jq &> /dev/null; then
    npu_util=$(npustat --npu-only --json 2>/dev/null \
      | jq -r '[.npu.npus[].utilization] | if length > 0 then add / length else empty end')
  fi

  if [ -z "$npu_util" ]; then
    return 1
  fi

  # Color gradient (purple shades for NPU)
  local bgcolor fgcolor
  if   ge "$npu_util" 90; then bgcolor='#9c36b5'; fgcolor='white';
  elif ge "$npu_util" 75; then bgcolor='#862e9c'; fgcolor='white';
  elif ge "$npu_util" 50; then bgcolor='#6c2d82'; fgcolor='white';
  elif ge "$npu_util" 25; then bgcolor='#522c68'; fgcolor='white';
  else                         bgcolor='#3b2b4e'; fgcolor='#888888';
  fi

  printf "#[bg=$bgcolor,fg=$fgcolor] 󰚩 NPU %3.0f%% #[default]" "$npu_util"
}

# Shared compute pool, as npustat reports it: free NPUs, plus the number of
# running / waiting jobs when the scheduler lists them
component-pool() {
  command -v npustat &> /dev/null && command -v jq &> /dev/null || return 1

  local free running waiting
  read -r free running waiting <<<"$(cached 10 pool tmo 5 npustat --npu-only --json \
    | jq -r '.scheduler | select(. != null and .error == null)
             | "\(.free.npu) \(.jobs.running // "-") \(.jobs.queued // "-")"' 2>/dev/null)" || true
  [ -n "$free" ] || return 0   # scheduler unreachable: show nothing

  # Highlight when jobs are waiting
  local bgcolor='#1f3a44' fgcolor='#888888'
  if [ "$waiting" != "-" ] && [ "$waiting" -gt 0 ]; then bgcolor='#0a6f8a'; fgcolor='white'; fi

  printf "#[bg=$bgcolor,fg=$fgcolor]  POOL %s free" "$free"
  if [ "$running" != "-" ]; then printf " %s run %s wait" "$running" "$waiting"; fi
  printf " #[default]"
}

# The paths whose filesystems the DISK gauge lists, one per line. This is
# per-machine state, so it lives outside the dotfiles repository.
disk-paths-file() {
  echo "${XDG_CONFIG_HOME:-$HOME/.config}/tmux-statusbar/disk-paths"
}

# Disk usage. With a list of paths (see set-disk-paths): each of them, always.
# Without one: the fullest local filesystem, and only at or above
# $DISK_WARN_PERCENT (90).
component-disk() {
  local conf percent mount
  conf=$(disk-paths-file)

  if [ ! -s "$conf" ]; then
    read -r percent mount <<<"$(tmo 2 df -P -l 2>/dev/null \
      | awk 'NR>1 && ($1 ~ /^\// || $6 == "/") { p=$5+0; if (p>m) {m=p; mp=$6} } END {if (mp != "") print m, mp}')" || true
    [ -n "$percent" ] || return 0
    [ "$percent" -ge "${DISK_WARN_PERCENT:-90}" ] || return 0

    printf "#[bg=#aa2626,fg=white]  DISK %s%% %s #[default]" "$percent" "${mount//#/##}"
    return 0
  fi

  # One block, one color, however full the filesystems are
  printf "#[bg=#aa2626,fg=white]  DISK"
  local path sep=""
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    percent=$(tmo 2 df -P "$path" 2>/dev/null | awk 'NR==2 { print $5+0 }') || true
    # a thin bar between one path and the next
    printf "%s %s %s%% " "$sep" "${path//#/##}" "${percent:-?}"
    sep="#[fg=#e08080]│#[fg=white]"
  done < "$conf"
  printf "#[default]"
}

# set-disk-paths <path>... : the paths the DISK gauge lists (none: back to
# showing the fullest filesystem when it is nearly full)
set-disk-paths() {
  local conf path kept=() skipped=()
  conf=$(disk-paths-file)

  # shellcheck disable=SC2048  # split on whitespace: one argument may hold several paths
  for path in $*; do
    path=${path/#\~/$HOME}
    if [ -d "$path" ]; then kept+=("$path"); else skipped+=("$path"); fi
  done

  if [ ${#kept[@]} -eq 0 ]; then
    rm -f "$conf"
  else
    mkdir -p "$(dirname "$conf")"
    printf '%s\n' "${kept[@]}" > "$conf"
  fi

  rm -f "${TMPDIR:-/tmp}/tmux-statusbar-$(id -u)/gauges"   # render anew, now

  if [ -n "$TMUX" ]; then
    tmux refresh-client -S
    if [ ${#skipped[@]} -gt 0 ]; then
      tmux display-message "DISK: not a directory, skipped: ${skipped[*]}"
    fi
  fi
}

# edit-disk-paths <client> : prompt on that client for the list of paths
# (no comma in the prompt text: command-prompt splits -p at commas)
edit-disk-paths() {
  local conf current=""
  conf=$(disk-paths-file)
  if [ -s "$conf" ]; then current=$(paste -sd ' ' "$conf"); fi

  tmux command-prompt -t "$1" -I "$current" -p "DISK paths (space-separated; empty = auto)" \
    "run-shell \"$cwd/statusbar.tmux set-disk-paths \\\"%%%\\\"\""
}

# Entry point
if [[ -z "$1" ]]; then
  main
elif declare -f "$1" > /dev/null; then
  "$@"
else
  echo "Unknown command: $1"
  exit 1
fi
