#!/bin/zsh
# Utility functions

# fix-dns: Fix slow DNS resolution using dnsmasq split DNS
# Usage: fix-dns [--check] [--force] [--revert]
#   --check:  Only diagnose, don't fix
#   --force:  Apply fix without confirmation
#   --revert: Restore original resolv.conf and stop dnsmasq
function fix-dns() {
    local check_only=false force=false revert=false
    local GREEN='\033[0;32m' YELLOW='\033[1;33m' RED='\033[0;31m' BLUE='\033[0;34m' NC='\033[0m'

    for arg in "$@"; do
        case "$arg" in
            --check) check_only=true ;;
            --force) force=true ;;
            --revert) revert=true ;;
            -h|--help)
                echo "fix-dns: Fix slow DNS resolution using dnsmasq split DNS"
                echo ""
                echo "Usage: fix-dns [--check] [--force] [--revert]"
                echo "  --check   Only diagnose DNS latency, don't fix"
                echo "  --force   Apply fix without confirmation"
                echo "  --revert  Restore original resolv.conf and stop dnsmasq"
                echo ""
                echo "Parses /etc/resolv.conf for custom nameservers and search domains,"
                echo "then configures dnsmasq to route internal domains via original DNS"
                echo "and public domains via Google DNS (8.8.8.8) for speed."
                return 0
                ;;
        esac
    done

    local _sudo=""
    [[ $EUID -ne 0 ]] && _sudo="sudo"

    # Revert mode: restore original resolv.conf and stop dnsmasq
    if [[ "$revert" == "true" ]]; then
        if [[ -f /etc/resolv.conf.pre-dnsmasq ]]; then
            echo -e "${BLUE}[DNS]${NC} Stopping dnsmasq..."
            $_sudo kill $(pidof dnsmasq) 2>/dev/null
            echo -e "${BLUE}[DNS]${NC} Restoring original resolv.conf..."
            $_sudo cp /etc/resolv.conf.pre-dnsmasq /etc/resolv.conf
            echo -e "${GREEN}[DNS]${NC} Reverted to original DNS configuration."
        else
            echo -e "${YELLOW}[DNS]${NC} No backup found (/etc/resolv.conf.pre-dnsmasq). Nothing to revert."
        fi
        return 0
    fi

    # Already configured check
    if grep -q "^nameserver 127.0.0.1" /etc/resolv.conf 2>/dev/null && pidof dnsmasq >/dev/null 2>&1; then
        echo -e "${GREEN}[DNS]${NC} dnsmasq split DNS is already active."
        echo -e "${BLUE}[DNS]${NC} Use 'fix-dns --revert' to restore original config."
        return 0
    fi

    # Measure DNS latency
    echo -ne "${BLUE}[DNS]${NC} Measuring DNS latency... "
    local dns_time=$(curl -w "%{time_namelookup}" -o /dev/null -s --connect-timeout 10 https://api.anthropic.com 2>/dev/null)

    if [[ -z "$dns_time" ]]; then
        echo -e "${RED}failed${NC} (curl error)"
        return 1
    fi

    local dns_ms=$(( ${dns_time} * 1000 ))
    printf "%s\n" "${dns_time}s (${dns_ms%.*}ms)"

    if (( ${dns_time} <= 1.0 )); then
        echo -e "${GREEN}[DNS]${NC} DNS resolution is fast (<1s). No fix needed."
        return 0
    fi

    echo -e "${YELLOW}[DNS]${NC} DNS resolution is slow (>1s)."

    if [[ "$check_only" == "true" ]]; then
        echo -e "${BLUE}[DNS]${NC} Run 'fix-dns' (without --check) to apply fix."
        return 0
    fi

    # Parse /etc/resolv.conf for custom nameservers and search domains
    local -a custom_ns=()
    local -a search_domains=()
    local search_line=""

    while IFS= read -r line; do
        case "$line" in
            nameserver\ *)
                local ns="${line#nameserver }"
                ns="${ns// /}"
                case "$ns" in
                    8.8.8.8|8.8.4.4|1.1.1.1|1.0.0.1|127.0.0.1|::1) ;;
                    *) custom_ns+=("$ns") ;;
                esac
                ;;
            search\ *)
                search_line="$line"
                local domains="${line#search }"
                for d in ${=domains}; do
                    search_domains+=("$d")
                done
                ;;
        esac
    done < /etc/resolv.conf

    echo -e "${BLUE}[DNS]${NC} Custom nameservers: ${custom_ns[*]:-none}"
    echo -e "${BLUE}[DNS]${NC} Search domains: ${search_domains[*]:-none}"

    # If no search domains or no custom nameservers, fall back to simple prepend
    if [[ ${#search_domains[@]} -eq 0 || ${#custom_ns[@]} -eq 0 ]]; then
        echo -e "${YELLOW}[DNS]${NC} No internal domains detected. Using simple Google DNS prepend."
        if [[ "$force" != "true" ]]; then
            echo -ne "${YELLOW}[DNS]${NC} Prepend Google DNS (8.8.8.8) to /etc/resolv.conf? [y/N] "
            read -r response
            [[ "$response" != [yY] ]] && { echo "Cancelled."; return 0; }
        fi
        local tmp=$(mktemp)
        grep -v "^nameserver 8.8.8.8$" /etc/resolv.conf > "$tmp" 2>/dev/null
        { echo "nameserver 8.8.8.8"; cat "$tmp"; } > "${tmp}.new"
        $_sudo cp "${tmp}.new" /etc/resolv.conf
        rm -f "$tmp" "${tmp}.new"
        local new_time=$(curl -w "%{time_namelookup}" -o /dev/null -s --connect-timeout 10 https://api.anthropic.com 2>/dev/null)
        echo -e "${GREEN}[DNS]${NC} Google DNS prepended. (${dns_time}s → ${new_time}s)"
        return 0
    fi

    # Install dnsmasq if needed
    if ! command -v dnsmasq >/dev/null 2>&1; then
        echo -e "${BLUE}[DNS]${NC} Installing dnsmasq..."
        $_sudo apt-get update -qq >/dev/null 2>&1
        $_sudo apt-get install -y -qq dnsmasq >/dev/null 2>&1
        # Prevent auto-start from interfering
        $_sudo kill $(pidof dnsmasq) 2>/dev/null
        if ! command -v dnsmasq >/dev/null 2>&1; then
            echo -e "${RED}[DNS]${NC} Failed to install dnsmasq."
            return 1
        fi
        echo -e "${GREEN}[DNS]${NC} dnsmasq installed."
    fi

    # Confirm before applying
    if [[ "$force" != "true" ]]; then
        echo -e "${BLUE}[DNS]${NC} Will configure split DNS:"
        echo -e "  Public domains → Google DNS (8.8.8.8, 8.8.4.4)"
        for d in "${search_domains[@]}"; do
            echo -e "  *.${d} → ${custom_ns[*]}"
        done
        echo -ne "${YELLOW}[DNS]${NC} Apply? [y/N] "
        read -r response
        [[ "$response" != [yY] ]] && { echo "Cancelled."; return 0; }
    fi

    # Stop existing dnsmasq
    $_sudo kill $(pidof dnsmasq) 2>/dev/null
    sleep 0.5

    # Backup original resolv.conf (only first time)
    [[ ! -f /etc/resolv.conf.pre-dnsmasq ]] && $_sudo cp /etc/resolv.conf /etc/resolv.conf.pre-dnsmasq

    # Generate dnsmasq split-dns config
    local conf="/etc/dnsmasq.d/split-dns.conf"
    local tmp_conf=$(mktemp)
    {
        echo "# Split DNS (generated by fix-dns)"
        echo "no-resolv"
        echo "server=8.8.8.8"
        echo "server=8.8.4.4"
        for d in "${search_domains[@]}"; do
            for ns in "${custom_ns[@]}"; do
                echo "server=/${d}/${ns}"
            done
        done
        echo "listen-address=127.0.0.1"
        echo "bind-interfaces"
        echo "cache-size=1000"
    } > "$tmp_conf"
    $_sudo mkdir -p /etc/dnsmasq.d
    $_sudo cp "$tmp_conf" "$conf"
    rm -f "$tmp_conf"

    # Update resolv.conf to use local dnsmasq
    local tmp_resolv=$(mktemp)
    {
        echo "nameserver 127.0.0.1"
        [[ -n "$search_line" ]] && echo "$search_line"
    } > "$tmp_resolv"
    $_sudo cp "$tmp_resolv" /etc/resolv.conf
    rm -f "$tmp_resolv"

    # Start dnsmasq with our config only (avoid default config conflicts)
    echo -e "${BLUE}[DNS]${NC} Starting dnsmasq..."
    if $_sudo dnsmasq -C "$conf" 2>&1; then
        echo -ne "${BLUE}[DNS]${NC} Verifying... "
        local new_time=$(curl -w "%{time_namelookup}" -o /dev/null -s --connect-timeout 10 https://api.anthropic.com 2>/dev/null)
        echo "${new_time}s"

        echo -e "${GREEN}[DNS]${NC} Split DNS active! (${dns_time}s → ${new_time}s)"
        echo -e "${BLUE}[DNS]${NC}   Public  → Google DNS (8.8.8.8)"
        for d in "${search_domains[@]}"; do
            echo -e "${BLUE}[DNS]${NC}   *.${d} → ${custom_ns[*]}"
        done
        echo -e "${BLUE}[DNS]${NC}   Revert: fix-dns --revert"
    else
        echo -e "${RED}[DNS]${NC} Failed to start dnsmasq. Reverting..."
        $_sudo cp /etc/resolv.conf.pre-dnsmasq /etc/resolv.conf 2>/dev/null
        return 1
    fi
}

# backup existing dotfiles (buo: back-up-original)
function buo() {
    backup_dir="$HOME/dotfiles_backup"
    for name in "$@"; do
        path="$HOME/$name"
        if [ -f "$path" ] || [ -h "$path" ] || [ -d "$path" ]; then
            mkdir -p "$backup_dir"
            new_path="$backup_dir/$name"
            printf "Found '$path'. Backing up to '$new_path'\n"
            mv "$path" "$new_path"
        fi
    done
}

# colorprint: display file with ANSI colors
function colorprint() {
    cat "$1" | sed -E 's/\[([0-9;]+)m/\x1b[\1m/g'
}

# rsync with custom port
function myrsync() {
    local port="$1"
    local remainder="$2"
    local cmd="rsync -avzhe 'ssh -p ${port}' ${remainder}"
    echo "$cmd"
    eval "$cmd"
}

# count files matching pattern
function howmany() {
    if [ -z "$1" ] || [ -z "$2" ]; then
        echo 'Count files with PATTERN in LOCATION'
        echo 'Usage: howmany LOCATION "PATTERN"'
        echo 'Example: howmany /path/to/images/ "*.jpg"'
        return 1
    fi
    set -o noglob
    local dirname="$1"
    local pattern="$2"
    find "${dirname}" -name "${pattern}" -printf '.' | wc -m
    set -o glob
}

# clean python cache files
function pyclean() {
    find . | grep -E '(/__pycache__$|\.pyc$|\.pyo$|\.ipynb_checkpoints$)' | xargs rm -rf
}

# fzf + vim integration
function fuzzyvim() {
    vim "$(fzf)"
}

# codex: launch Codex CLI, self-updating only when npm has a newer version
function codex() {
    local current latest
    current="$(command codex --version 2>/dev/null | awk '{print $NF}')"
    latest="$(timeout 10 npm view @openai/codex version 2>/dev/null)"
    if [[ -n "$latest" && "$current" != "$latest" ]]; then
        echo "codex: updating ${current:-unknown} -> ${latest}"
        command codex update
    fi
    command codex --yolo --search -m gpt-5.6-sol \
        -c 'model_reasoning_effort="high"' --disable fast_mode "$@"
}

# =============================================================================
# Accelerator Device Selection Functions
# =============================================================================
# Device visibility control for hardware accelerators:
# - NVIDIA GPU:       CUDA_VISIBLE_DEVICES
# - Intel Gaudi/HPU:  HABANA_VISIBLE_DEVICES
# - Mobilint NPU:     MACCEL_VISIBLE_DEVICES
#
# Short aliases: ug (GPU), uh (HPU), um (Mobilint NPU)
# Selected devices are displayed in the shell prompt (see zsh-theme).
# =============================================================================

# GPU device selection (NVIDIA CUDA)
# Usage: ug [device_ids]
#   ug 0      - Use GPU 0 only
#   ug 0,1    - Use GPUs 0 and 1
#   ug        - Clear selection (use all available)
function usegpu() {
    if [ -n "$1" ]; then
        export CUDA_VISIBLE_DEVICES="$1"
    else
        unset CUDA_VISIBLE_DEVICES
    fi
}
alias ug='usegpu'

# HPU device selection (Intel Gaudi / Habana)
# Usage: uh [device_ids]
#   uh 0      - Use HPU 0 only
#   uh 0,1    - Use HPUs 0 and 1
#   uh        - Clear selection (use all available)
function usehpu() {
    if [ -n "$1" ]; then
        export HABANA_VISIBLE_DEVICES="$1"
    else
        unset HABANA_VISIBLE_DEVICES
    fi
}
alias uh='usehpu'

# Mobilint NPU device selection
# Usage: um [device_ids]
#   um 0      - Use NPU 0 only
#   um 0,1    - Use NPUs 0 and 1
#   um        - Clear selection (use all available)
#
# MACCEL_VISIBLE_DEVICES: Environment variable for Mobilint Inc. NPU accelerators.
# Similar to CUDA_VISIBLE_DEVICES, this controls which NPU devices are visible
# to Mobilint's runtime and frameworks.
function usemaccel() {
    if [ -n "$1" ]; then
        export MACCEL_VISIBLE_DEVICES="$1"
    else
        unset MACCEL_VISIBLE_DEVICES
    fi
}
alias um='usemaccel'

# PYTHONPATH setting
# Usage: up [path]
#   up .        - Set PYTHONPATH to current directory
#   up /path    - Set PYTHONPATH to specified path
#   up          - Clear PYTHONPATH
function up() {
    if [ -n "$1" ]; then
        if [ "$1" = "." ]; then
            export PYTHONPATH="$(pwd)"
        else
            export PYTHONPATH="$1"
        fi
    else
        unset PYTHONPATH
    fi
}

# cc_schedule: Open Claude Code in current tmux pane and auto-send message
# Usage: cc_schedule <delay> <message>
#   cc_schedule 1h "run tests"    - In 1h, open claude and send "run tests"
#   cc_schedule 30m "deploy"      - In 30m, open claude and send "deploy"
#   cc_schedule 0 "hi"            - Immediately open claude and send "hi"
function cc_schedule() {
    if [[ -z "$1" || -z "$2" ]]; then
        echo "Usage: cc_schedule <delay> <message>"
        echo "  cc_schedule 1h \"run all tests\""
        echo "  cc_schedule 30m \"deploy to prod\""
        echo "  cc_schedule 0 \"hi\"  (immediate)"
        return 1
    fi

    if [[ -z "$TMUX_PANE" ]]; then
        echo "[cc_schedule] Error: not inside tmux"
        return 1
    fi

    local delay="$1"
    shift
    local msg="$*"
    local pane="$TMUX_PANE"

    if [[ "$delay" == "0" ]]; then
        (while ! tmux capture-pane -t "$pane" -p 2>/dev/null | grep -q "❯"; do sleep 0.5; done && sleep 2 && tmux send-keys -t "$pane" "$msg" C-m) &
        claude
    else
        echo "[cc_schedule] Will run in $delay"
        echo "[cc_schedule] Message: $msg"
        (sleep "$delay" && \
            tmux send-keys -t "$pane" "claude" C-m && \
            sleep 1 && \
            while ! tmux capture-pane -t "$pane" -p 2>/dev/null | grep -q "❯"; do sleep 0.5; done && \
            sleep 2 && \
            tmux send-keys -t "$pane" "$msg" C-m) &
        echo "[cc_schedule] Background PID: $!"
    fi
}

# Dotfiles Quick Reference
# Usage: dothelp [category]
#   dothelp         - Show all categories
#   dothelp alias   - Show aliases only
#   dothelp func    - Show functions only
#   dothelp key     - Show keybindings only
#   dothelp accel   - Show accelerator commands
function dothelp() {
    local CYAN='\033[0;36m' GREEN='\033[0;32m' YELLOW='\033[1;33m'
    local MAGENTA='\033[0;35m' BLUE='\033[0;34m' BOLD='\033[1m'
    local DIM='\033[2m' NC='\033[0m'

    _header() { echo -e "\n${BOLD}${CYAN}━━━ $1 ━━━${NC}"; }
    _cmd() { printf "  ${GREEN}%-14s${NC} %s\n" "$1" "$2"; }
    _key() { printf "  ${YELLOW}%-14s${NC} %s\n" "$1" "$2"; }

    local show_all=true
    [[ -n "$1" ]] && show_all=false

    # Header
    echo -e "${BOLD}${MAGENTA}╔════════════════════════════════════════╗${NC}"
    echo -e "${BOLD}${MAGENTA}║       ${CYAN}dotfiles Quick Reference${MAGENTA}         ║${NC}"
    echo -e "${BOLD}${MAGENTA}╚════════════════════════════════════════╝${NC}"

    # Accelerator & Environment
    if [[ "$show_all" == true || "$1" == "accel" || "$1" == "env" ]]; then
        _header "Accelerator & Environment"
        _cmd "ug <ids>" "Set CUDA_VISIBLE_DEVICES (prompt: cuda:X)"
        _cmd "uh <ids>" "Set HABANA_VISIBLE_DEVICES (prompt: habana:X)"
        _cmd "um <ids>" "Set MACCEL_VISIBLE_DEVICES (prompt: maccel:X)"
        _cmd "up <path>" "Set PYTHONPATH (prompt: pypath:~)"
        _cmd "gpu" "Watch gpustat (NVIDIA)"
        _cmd "npu" "Watch npustat (Mobilint + scheduler pool)"
        _cmd "scheduler-cli" "Shared pool CLI (auto-updates first)"
        _cmd "hpusmi" "Watch hl-smi (Intel Gaudi)"
    fi

    # Common Aliases
    if [[ "$show_all" == true || "$1" == "alias" ]]; then
        _header "Common Aliases"
        _cmd "vim" "nvim"
        _cmd "ls" "eza (modern ls)"
        _cmd "cd" "zoxide (smart cd)"
        _cmd "bat" "batcat (syntax highlight)"
        _cmd "df" "duf (disk usage)"
        _cmd "jl / jla" "Jupyter Lab (local / all IPs)"
        _cmd "claude" "Claude Code (auto-updates OMC)"
    fi

    # Utility Functions
    if [[ "$show_all" == true || "$1" == "func" ]]; then
        _header "Utility Functions"
        _cmd "dotup" "Update dotfiles (git + plugins + secrets)"
        _cmd "dotup-full" "Full update (+ packages)"
        _cmd "dotsecret" "Save secrets to private repo"
        _cmd "dotcd" "cd to ~/.dotfiles"
        _cmd "omc update" "Update Oh-My-ClaudeCode"
        _cmd "fix-dns" "Fix slow DNS (dnsmasq split DNS)"
        _cmd "pyclean" "Remove __pycache__ files"
        _cmd "fuzzyvim" "Open file with fzf + vim"
        _cmd "howmany" "Count files matching pattern"
        _cmd "cc_schedule" "Schedule Claude Code (delay + msg)"
    fi

    # Neovim Keybindings
    if [[ "$show_all" == true || "$1" == "key" || "$1" == "vim" ]]; then
        _header "Neovim Keys (Leader: ,)"
        _key ",s" "Save file"
        _key ",R" "Reload config"
        _key "@" "Clear search highlight"
        _key "<C-p>" "Find files (Telescope)"
        _key "<C-o>" "Live grep"
        _key "[b / ]b" "Prev/Next buffer"
        _key ",g" "Go back (after goto-def)"
        _key "<F8>" "Toggle paste mode"
        _key "<F9>" "Toggle line numbers"
        _key "y / yy" "Yank to system clipboard"
        _key ",b / ,v" "Insert ipdb breakpoint"
    fi

    # Tmux Keybindings
    if [[ "$show_all" == true || "$1" == "key" || "$1" == "tmux" ]]; then
        _header "Tmux Keys (Prefix: Ctrl-A)"
        _key "v" "Vertical split (side by side)"
        _key "s" "Horizontal split (top/bottom)"
        _key "h/j/k/l" "Navigate panes"
        _key "c" "New window"
        _key "0-9" "Select window by number"
        _key "q" "Display pane numbers"
        _key "r" "Reload config"
        _key "e" "Toggle sync mode"
        _key "> / <" "Resize pane width"
        _key "+ / -" "Resize pane height"
        _key "Esc/Enter" "Enter copy mode"
    fi

    # Plugins
    if [[ "$show_all" == true || "$1" == "plugin" || "$1" == "plugins" ]]; then
        _header "Neovim Plugins (Lazy.nvim)"
        _cmd "telescope" "Fuzzy finder (<C-p>, <C-o>)"
        _cmd "nvim-cmp" "Autocompletion"
        _cmd "treesitter" "Syntax highlighting"
        _cmd "gitsigns" "Git integration"
        _cmd "codeium" "AI code completion"
        _cmd "nvim-tree" "File explorer"
        _cmd "barbar" "Buffer tabs"
        _cmd "mason" "LSP auto-installer"

        _header "Zsh Plugins (zplug)"
        _cmd "alias-tips" "Shows alias hints"
        _cmd "syntax-hl" "Command highlighting"
        _cmd "autosugg" "Fish-like suggestions"
        _cmd "fzf + fd" "Fuzzy file finding"
        _cmd "zoxide" "Smart cd (z command)"

        _header "Tmux Plugins (TPM)"
        _cmd "resurrect" "Session save/restore"
        _cmd "continuum" "Auto save sessions"
        _cmd "extrakto" "Text extraction (prefix+tab)"
    fi

    # Footer
    echo -e "\n${DIM}Usage: dothelp [alias|func|key|accel|vim|tmux|plugin]${NC}"
    echo -e "${DIM}Full docs: cat ~/.dotfiles/README.md${NC}"
}

# ocxdash: Start the opencodex proxy + dashboard on a given port
# Usage: ocxdash [-bg|-fg] [--port <port>] [--local] [--stop] [--status]
#   -fg (default): run in foreground (Ctrl-C to stop)
#   -bg:           run in background via nohup, log to ~/.opencodex/ocxdash.log
#   --port <port>: proxy/dashboard port (default: current effective port)
#   --local:       bind 127.0.0.1 only (default binds 0.0.0.0, external access)
#   --stop:        stop the running proxy
#   --status:      show proxy status
# External bind requires an auth token (OPENCODEX_API_AUTH_TOKEN); one is
# auto-generated and persisted in ~/.opencodex/ocxdash.token if unset.
# An external bind also gets a keyless 127.0.0.1 listener on the first free port
# above the proxy port, so a local `ocx claude` runs without ANTHROPIC_AUTH_TOKEN.

# Prints the keyless loopback port, configuring one when none is usable.
function _ocxdash_loopback_listener() {
    local proxy_port="$1" current candidate
    [[ "$proxy_port" == <-> ]] || return 1
    if [[ "$(ocx config get unauthenticatedLoopbackListener.enabled 2>/dev/null)" == "true" ]]; then
        current="$(ocx config get unauthenticatedLoopbackListener.port 2>/dev/null)"
        if [[ "$current" == <-> && "$current" != "$proxy_port" ]]; then
            echo "$current"
            return 0
        fi
    fi
    for (( candidate = proxy_port + 1; candidate <= proxy_port + 100 && candidate <= 65535; candidate++ )); do
        python3 -c 'import socket,sys; socket.socket().bind(("127.0.0.1", int(sys.argv[1])))' \
            "$candidate" 2>/dev/null || continue
        ocx config set unauthenticatedLoopbackListener \
            "{\"enabled\":true,\"port\":$candidate}" > /dev/null || return 1
        echo "$candidate"
        return 0
    done
    return 1
}

function ocxdash() {
    local mode=fg port="" host="0.0.0.0" log="$HOME/.opencodex/ocxdash.log"
    local tokfile="$HOME/.opencodex/ocxdash.token"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -bg|--bg|--background) mode=bg; shift ;;
            -fg|--fg|--foreground) mode=fg; shift ;;
            --port|-p) port="$2"; shift 2 ;;
            --port=*) port="${1#--port=}"; shift ;;
            --local) host="127.0.0.1"; shift ;;
            --stop) ocx stop; return $? ;;
            --status) ocx status; return $? ;;
            -h|--help)
                echo "ocxdash: Start the opencodex proxy + dashboard"
                echo ""
                echo "Usage: ocxdash [-bg|-fg] [--port <port>] [--local] [--stop] [--status]"
                echo "  -fg            Run in foreground (default, Ctrl-C to stop)"
                echo "  -bg            Run in background (log: $log)"
                echo "  --port <port>  Dashboard/proxy port (e.g. --port 10000)"
                echo "  --local        Bind 127.0.0.1 only (default: 0.0.0.0)"
                echo "  --stop         Stop the running proxy"
                echo "  --status       Show proxy status"
                return 0
                ;;
            *) echo "ocxdash: unknown option: $1 (see ocxdash --help)"; return 1 ;;
        esac
    done

    ocx config set hostname "$host" > /dev/null || return 1

    # Non-loopback bind requires a data-plane credential.
    if [[ "$host" != "127.0.0.1" && -z "$OPENCODEX_API_AUTH_TOKEN" ]]; then
        if [[ ! -s "$tokfile" ]]; then
            ( umask 077; openssl rand -hex 24 > "$tokfile" ) || return 1
            echo "🔑 Generated auth token: $tokfile"
        fi
        export OPENCODEX_API_AUTH_TOKEN="$(<"$tokfile")"
    fi

    local loopback_port=""
    if [[ "$host" != "127.0.0.1" ]]; then
        loopback_port="$(_ocxdash_loopback_listener "${port:-$(ocx config get port 2>/dev/null)}")" \
            || echo "⚠ No keyless loopback listener configured; local ocx claude needs the auth token"
        [[ -n "$loopback_port" ]] && echo "🔓 Keyless local listener: http://127.0.0.1:$loopback_port"
    fi

    local -a args
    [[ -n "$port" ]] && args=(--port "$port")

    if [[ "$mode" == "bg" ]]; then
        nohup ocx start "${args[@]}" > "$log" 2>&1 &
        disown
        local pid=$!
        # Wait briefly for the server to come up
        local i
        for i in {1..20}; do
            ocx health > /dev/null 2>&1 && break
            sleep 0.5
        done
        if ocx health > /dev/null 2>&1; then
            local p="${port:-$(ocx resolve --json 2>/dev/null | grep -o '"effective":[0-9]*' | head -1 | cut -d: -f2)}"
            echo "✅ opencodex running in background (pid $pid, bind $host)"
            echo "   Dashboard: http://$(hostname -I 2>/dev/null | awk '{print $1}' || echo localhost):$p/"
            echo "   Log: $log"
            [[ "$host" != "127.0.0.1" ]] && echo "   API auth token: $tokfile"
        else
            echo "❌ opencodex failed to start; check $log"
            return 1
        fi
    else
        ocx start "${args[@]}"
    fi
}
