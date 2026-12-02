#!/bin/bash

# When running under sudo, use the real user's HOME directory
if [[ -n "${SUDO_USER:-}" ]]; then
    HOME=$(getent passwd "$SUDO_USER" | cut -d: -f6)
    export HOME
fi

# linuxbrew can shadow the system toolchain (as/ld) with binaries that
# require a newer glibc than the host provides, breaking every source build.
PATH=$(printf '%s' "$PATH" | tr ':' '\n' | grep -v '/linuxbrew/' | paste -sd: -)
export PATH

#####################################
# Load Version Configuration
#####################################
DOT_DIR="${MYDOTFILES:-$HOME/.dotfiles}"
if [[ -f "$DOT_DIR/config/versions.sh" ]]; then
    source "$DOT_DIR/config/versions.sh"
fi

#####################################
# Color Definitions
#####################################
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
MAGENTA='\033[1;35m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color
BOLD='\033[1m'

# Track failures
declare -a FAILED_PACKAGES=()

#####################################
# Logging Functions
#####################################
log_section() {
    echo -e "\n${MAGENTA}${BOLD}═══════════════════════════════════════${NC}"
    echo -e "${MAGENTA}${BOLD}  $1${NC}"
    echo -e "${MAGENTA}${BOLD}═══════════════════════════════════════${NC}"
}

log_install() { echo -e "${CYAN}[INSTALLING]${NC} $1 via ${BOLD}$2${NC}..."; }
log_success() { echo -e "${GREEN}[SUCCESS]${NC} $1 installed via $2"; }
log_warn() { echo -e "${YELLOW}[FALLBACK]${NC} $1: $2"; }
log_error() {
    echo -e "${RED}[FAILED]${NC} $1 via $2"
    FAILED_PACKAGES+=("$1 ($2)")
}
log_info() { echo -e "${BLUE}[INFO]${NC} $1"; }
log_skip() { echo -e "${YELLOW}[SKIP]${NC} $1 already installed"; }

#####################################
# Installation Helper Functions
#####################################

install_by_apt() {
    local pkg="$1"
    local installed candidate
    installed=$(apt-cache policy "$pkg" 2>/dev/null | awk '/Installed:/{print $2}')
    candidate=$(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/{print $2}')
    if [[ -n "$installed" && "$installed" != "(none)" ]]; then
        if [[ "$installed" == "$candidate" ]]; then
            log_skip "$pkg ($installed)"
            return 0
        fi
        log_info "$pkg $installed installed, but $candidate available"
    elif [[ "$candidate" == "(none)" ]]; then
        # Virtual/transitional package — check via simulate
        if apt-get install -s "$pkg" 2>/dev/null | grep -q "is already the newest version\|0 upgraded, 0 newly installed"; then
            log_skip "$pkg"
            return 0
        fi
    fi
    log_install "$pkg" "apt"
    if DEBIAN_FRONTEND=noninteractive apt-get install -y "$pkg" >/dev/null 2>&1; then
        log_success "$pkg" "apt"
        return 0
    else
        log_error "$pkg" "apt"
        return 1
    fi
}

install_by_cargo() {
    local pkg="$1"
    local use_locked="${2:-true}"
    local args=""
    [[ "$use_locked" == "true" ]] && args="--locked"

    # Check if already installed via cargo install --list (avoids full recompilation)
    if cargo install --list 2>/dev/null | grep -q "^$pkg "; then
        log_skip "$pkg"
        return 0
    fi

    log_install "$pkg" "cargo (compiling from source, this may take a few minutes...)"
    if cargo install $args "$pkg"; then
        log_success "$pkg" "cargo"
        return 0
    else
        # Retry without --locked if it failed
        if [[ "$use_locked" == "true" ]]; then
            log_warn "$pkg" "Retrying without --locked..."
            if cargo install "$pkg"; then
                log_success "$pkg" "cargo"
                return 0
            fi
        fi
        log_error "$pkg" "cargo"
        return 1
    fi
}

install_by_uv() {
    local pkg="$1"
    shift

    # Parse options
    local editable=false
    local pkg_path=""
    local python_version=""
    local with_deps=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
        --editable)
            editable=true
            pkg_path="$2"
            shift 2
            ;;
        --python)
            python_version="$2"
            shift 2
            ;;
        --with)
            with_deps="$2"
            shift 2
            ;;
        *) shift ;;
        esac
    done

    # For editable installs, always reinstall (local dev package, version comparison meaningless)
    # Set SETUPTOOLS_SCM_PRETEND_VERSION to avoid git tag lookup failures
    # (harmless for packages that don't use setuptools_scm)
    if [[ "$editable" == "true" ]]; then
        log_install "$pkg" "uv pip --system -e"
        if SETUPTOOLS_SCM_PRETEND_VERSION=0.0.dev0 uv pip install --system -e "$pkg_path" >/dev/null 2>&1; then
            log_success "$pkg" "uv pip --system -e"
            return 0
        fi
        log_warn "$pkg" "Trying pip install -e..."
        if SETUPTOOLS_SCM_PRETEND_VERSION=0.0.dev0 pip install --break-system-packages -e "$pkg_path" >/dev/null 2>&1; then
            log_success "$pkg" "pip -e"
            return 0
        fi
        log_error "$pkg" "pip -e"
        return 1
    fi

    # Non-editable: if already installed, try upgrade
    if uv tool list 2>/dev/null | grep -q "^$pkg "; then
        local output
        output=$(uv tool upgrade "$pkg" 2>&1)
        if [[ $? -eq 0 ]]; then
            if echo "$output" | grep -qi "already up to date\|Nothing to upgrade"; then
                log_skip "$pkg"
            else
                log_success "$pkg" "uv tool upgrade"
            fi
            return 0
        fi
        # upgrade failed → fall through to reinstall
    fi

    # Build uv tool install command
    local uv_args=("$pkg")
    [[ -n "$python_version" ]] && uv_args+=("--python" "$python_version")
    [[ -n "$with_deps" ]] && uv_args+=("--with" "$with_deps")

    local method="uv tool"
    [[ -n "$python_version" ]] && method="uv tool (python $python_version)"

    # Try 1: uv tool install
    log_install "$pkg" "$method"
    if uv tool install "${uv_args[@]}" >/dev/null 2>&1; then
        log_success "$pkg" "$method"
        return 0
    fi

    # Try 2: uv pip install --system (only if no special options)
    if [[ -z "$python_version" && -z "$with_deps" ]]; then
        log_warn "$pkg" "Trying uv pip --system..."
        if uv pip install --system "$pkg" >/dev/null 2>&1; then
            log_success "$pkg" "uv pip --system"
            return 0
        fi

        # Try 3: pip install
        log_warn "$pkg" "Trying pip install..."
        if pip install --break-system-packages "$pkg" >/dev/null 2>&1; then
            log_success "$pkg" "pip"
            return 0
        fi
    fi

    log_error "$pkg" "all methods"
    return 1
}

install_by_script() {
    local pkg="$1"
    local url="$2"
    local post_cmd="${3:-}"
    local shell="${4:-bash}"

    # Skip if command already exists
    if command -v "$pkg" >/dev/null 2>&1; then
        log_skip "$pkg"
        return 0
    fi

    log_install "$pkg" "script"
    local output
    output=$(curl -sSfL "$url" 2>/dev/null | "$shell" 2>&1)
    local ret=$?
    if [[ $ret -eq 0 ]]; then
        [[ -n "$post_cmd" ]] && eval "$post_cmd"
        log_success "$pkg" "script"
        return 0
    fi
    log_error "$pkg" "script"
    return 1
}

#####################################
# Custom Install Functions
#####################################

install_tmux() {
    local version="${VERSION_TMUX:-3.7c}"
    local build_dir ret
    # Require a release number, never a moving tag such as "latest".
    if [[ ! "$version" =~ ^[0-9]+\.[0-9]+[a-z]?$ ]]; then
        log_error "tmux-$version" "invalid release version"
        return 1
    fi
    log_install "tmux-$version" "source (--enable-sixel)"
    if ! build_dir=$(mktemp -d); then
        log_error "tmux-$version" "temporary build directory"
        return 1
    fi
    # Rebuild even at the same version: tmux -V cannot prove SIXEL support.
    # Installing the binary does not restart any running tmux server.
    (
        cd "$build_dir" &&
            curl -fSL --retry 3 -o tmux.tar.gz \
                "https://github.com/tmux/tmux/releases/download/$version/tmux-$version.tar.gz" &&
            tar xzf tmux.tar.gz &&
            cd "tmux-$version" &&
            ./configure --prefix=/usr/local --enable-sixel &&
            make -j"$(nproc)" &&
            make install
    )
    ret=$?
    rm -rf -- "$build_dir"
    if [[ $ret -eq 0 ]]; then
        hash -r
        log_success "tmux-$version" "source (--enable-sixel)"
    else
        log_error "tmux-$version" "source (--enable-sixel)"
    fi
    return "$ret"
}

install_rust() {
    [[ -f "$HOME/.cargo/env" ]] && source "$HOME/.cargo/env"
    if command -v rustup >/dev/null 2>&1; then
        # Ensure a default toolchain is set
        if ! rustup default >/dev/null 2>&1; then
            log_info "no default rust toolchain, installing stable..."
            rustup default stable >/dev/null 2>&1
        fi
        log_info "rust/cargo found, checking for updates..."
        rustup update >/dev/null 2>&1
        log_skip "rust/cargo"
        return 0
    fi
    log_install "rust" "rustup"
    if curl https://sh.rustup.rs -sSf | sh -s -- -y >/dev/null 2>&1; then
        export PATH="$HOME/.cargo/bin:$PATH"
        log_success "rust" "rustup"
        return 0
    fi
    log_error "rust" "rustup"
    return 1
}

install_lua() {
    local version="${1:-${VERSION_LUA:-5.1.5}}"
    if command -v lua >/dev/null 2>&1; then
        local installed
        installed=$(lua -v 2>&1 | grep -oP '\d+\.\d+\.\d+')
        if [[ "$installed" == "$version" ]]; then
            log_skip "lua ($version)"
            return 0
        fi
        log_info "lua $installed installed, but $version requested"
    fi
    log_install "lua-$version" "source"
    local build_dir=$(mktemp -d)
    (
        cd "$build_dir"
        wget -q "http://www.lua.org/ftp/lua-$version.tar.gz"
        tar zxf "lua-$version.tar.gz"
        cd "lua-$version"
        make linux test >/dev/null 2>&1
        make install >/dev/null 2>&1
    )
    local ret=$?
    rm -rf "$build_dir"
    if [[ $ret -eq 0 ]]; then
        log_success "lua-$version" "source"
    else
        log_error "lua-$version" "source"
    fi
    return $ret
}

install_luarocks() {
    local version="${1:-${VERSION_LUAROCKS:-3.11.1}}"
    if command -v luarocks >/dev/null 2>&1; then
        local installed
        installed=$(luarocks --version 2>/dev/null | head -1 | grep -oP '\d+\.\d+\.\d+')
        if [[ "$installed" == "$version" ]]; then
            log_skip "luarocks ($version)"
            return 0
        fi
        log_info "luarocks $installed installed, but $version requested"
    fi
    log_install "luarocks-$version" "source"
    local build_dir=$(mktemp -d)
    (
        cd "$build_dir"
        wget -q "https://luarocks.org/releases/luarocks-$version.tar.gz"
        tar zxpf "luarocks-$version.tar.gz"
        cd "luarocks-$version"
        ./configure >/dev/null 2>&1 && make >/dev/null 2>&1 && make install >/dev/null 2>&1
    )
    local ret=$?
    rm -rf "$build_dir"
    if [[ $ret -eq 0 ]]; then
        log_success "luarocks-$version" "source"
        luarocks install luasocket >/dev/null 2>&1
    else
        log_error "luarocks-$version" "source"
    fi
    return $ret
}

install_neovim() {
    local version="${1:-${VERSION_NEOVIM:-v0.12.5}}"
    if command -v nvim >/dev/null 2>&1; then
        local installed
        installed=$(nvim --version 2>/dev/null | head -1 | grep -oP 'v\d+\.\d+\.\d+')
        if [[ "$installed" == "$version" ]]; then
            log_skip "neovim ($version)"
            return 0
        fi
        log_info "neovim $installed installed, but $version requested"
    fi
    log_install "neovim-$version" "source"

    # Install build dependencies, then build in an isolated temporary directory.
    if ! DEBIAN_FRONTEND=noninteractive apt-get install -y --no-upgrade ninja-build gettext cmake unzip curl build-essential; then
        log_error "neovim-$version" "build dependencies"
        return 1
    fi
    local build_dir ret
    if ! build_dir=$(mktemp -d); then
        log_error "neovim-$version" "temporary build directory"
        return 1
    fi
    (
        git clone --depth 1 https://github.com/neovim/neovim -b "$version" "$build_dir/neovim" &&
            cd "$build_dir/neovim" &&
            CC=gcc CXX=g++ make CMAKE_BUILD_TYPE=RelWithDebInfo CMAKE_INSTALL_PREFIX=/usr/local &&
            # make install never deletes files the previous version shipped, so
            # install into a fresh runtime and restore the old one on failure.
            rt=/usr/local/share/nvim/runtime &&
            rm -rf -- "$rt.old" &&
            { [[ ! -e "$rt" ]] || mv -- "$rt" "$rt.old"; } &&
            if make install; then
                rm -rf -- "$rt.old"
            else
                rm -rf -- "$rt"
                [[ ! -e "$rt.old" ]] || mv -- "$rt.old" "$rt"
                false
            fi
    )
    ret=$?
    rm -rf -- "$build_dir"
    if [[ $ret -eq 0 ]]; then
        hash -r
        log_success "neovim-$version" "source"
    else
        log_error "neovim-$version" "source"
    fi
    return "$ret"
}

install_vscode_cpptools() {
    local version="${1:-${VERSION_VSCODE_CPPTOOLS:-v1.24.1}}"
    log_install "vscode-cpptools-$version" "github"
    local url="https://github.com/microsoft/vscode-cpptools/releases/download/$version/cpptools-linux-x64.vsix"
    local dest_dir="$HOME/cpptools-linux-x64"

    rm -rf "$dest_dir" cpptools-linux-x64.vsix
    if wget -q "$url" -O cpptools-linux-x64.vsix && unzip -q cpptools-linux-x64.vsix -d "$dest_dir"; then
        rm -f cpptools-linux-x64.vsix
        log_success "vscode-cpptools-$version" "github"
        return 0
    fi
    rm -f cpptools-linux-x64.vsix
    log_error "vscode-cpptools-$version" "github"
    return 1
}

optimize_dns() {
    log_install "dns-optimization" "dnsmasq split DNS"

    # Skip if dnsmasq split DNS is already active
    if grep -q "^nameserver 127.0.0.1" /etc/resolv.conf 2>/dev/null && pidof dnsmasq >/dev/null 2>&1; then
        log_info "dnsmasq split DNS already active"
        return 0
    fi

    # Measure DNS latency
    local dns_time
    dns_time=$(curl -w "%{time_namelookup}" -o /dev/null -s --connect-timeout 10 https://api.anthropic.com 2>/dev/null)

    if [[ -z "$dns_time" ]]; then
        log_info "Could not measure DNS latency (network unavailable)"
        return 0
    fi

    # Check if DNS is slow (threshold: 1 second, awk avoids bc dependency)
    if awk "BEGIN {exit !($dns_time <= 1.0)}" 2>/dev/null; then
        log_info "DNS resolution is fast (${dns_time}s). No optimization needed."
        return 0
    fi

    log_warn "dns" "DNS resolution slow (${dns_time}s), setting up split DNS..."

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
                local IFS=' '
                read -ra domains <<< "${line#search }"
                search_domains+=("${domains[@]}")
                ;;
        esac
    done < /etc/resolv.conf

    # If no split DNS needed (no custom NS + search domain pair), simple prepend
    if [[ ${#search_domains[@]} -eq 0 || ${#custom_ns[@]} -eq 0 ]]; then
        if ! head -n 1 /etc/resolv.conf 2>/dev/null | grep -q "^nameserver 8.8.8.8"; then
            local tmp=$(mktemp)
            grep -v "^nameserver 8.8.8.8$" /etc/resolv.conf > "$tmp" 2>/dev/null
            { echo "nameserver 8.8.8.8"; cat "$tmp"; } > "${tmp}.new"
            cp "${tmp}.new" /etc/resolv.conf
            rm -f "$tmp" "${tmp}.new"
        fi
        local new_time=$(curl -w "%{time_namelookup}" -o /dev/null -s --connect-timeout 10 https://api.anthropic.com 2>/dev/null)
        log_success "dns-optimization" "Google DNS prepend (${dns_time}s → ${new_time}s)"
        return 0
    fi

    # Install dnsmasq if needed
    if ! command -v dnsmasq >/dev/null 2>&1; then
        log_install "dnsmasq" "apt"
        if DEBIAN_FRONTEND=noninteractive apt-get install -y -qq dnsmasq >/dev/null 2>&1; then
            log_success "dnsmasq" "apt"
        else
            log_error "dnsmasq" "apt"
            # Fallback to simple prepend
            local tmp=$(mktemp)
            grep -v "^nameserver 8.8.8.8$" /etc/resolv.conf > "$tmp" 2>/dev/null
            { echo "nameserver 8.8.8.8"; cat "$tmp"; } > "${tmp}.new"
            cp "${tmp}.new" /etc/resolv.conf
            rm -f "$tmp" "${tmp}.new"
            log_warn "dns" "Fell back to Google DNS prepend"
            return 0
        fi
    fi

    # Stop existing dnsmasq (may have auto-started after install)
    kill "$(pidof dnsmasq)" 2>/dev/null
    sleep 0.5

    # Backup original resolv.conf (only first time)
    [[ ! -f /etc/resolv.conf.pre-dnsmasq ]] && cp /etc/resolv.conf /etc/resolv.conf.pre-dnsmasq

    # Generate dnsmasq split-dns config
    local conf="/etc/dnsmasq.d/split-dns.conf"
    mkdir -p /etc/dnsmasq.d
    {
        echo "# Split DNS (generated by optimize_dns)"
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
    } > "$conf"

    # Update resolv.conf to use local dnsmasq
    {
        echo "nameserver 127.0.0.1"
        [[ -n "$search_line" ]] && echo "$search_line"
    } > /etc/resolv.conf

    # Start dnsmasq with our config only
    if dnsmasq -C "$conf" 2>/dev/null; then
        local new_time=$(curl -w "%{time_namelookup}" -o /dev/null -s --connect-timeout 10 https://api.anthropic.com 2>/dev/null)
        log_success "dns-optimization" "dnsmasq split DNS (${dns_time}s → ${new_time}s)"
    else
        # Revert on failure
        cp /etc/resolv.conf.pre-dnsmasq /etc/resolv.conf 2>/dev/null
        log_error "dns-optimization" "dnsmasq failed to start, reverted"
        return 1
    fi
}

install_docker() {
    if command -v docker >/dev/null 2>&1; then
        log_skip "docker ($(docker --version 2>/dev/null | grep -oP '\d+\.\d+\.\d+'))"
        return 0
    fi
    log_install "docker" "docker repo"

    DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl >/dev/null 2>&1
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc 2>/dev/null
    chmod a+r /etc/apt/keyrings/docker.asc

    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "${VERSION_CODENAME}") stable" |
        tee /etc/apt/sources.list.d/docker.list >/dev/null

    apt-get update >/dev/null 2>&1
    if DEBIAN_FRONTEND=noninteractive apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null 2>&1; then
        # DinD: overlayfs-on-overlayfs fails; use fuse-overlayfs if running inside a container
        if [[ -f /.dockerenv ]] && command -v fuse-overlayfs >/dev/null 2>&1; then
            mkdir -p /etc/docker
            echo '{"storage-driver":"fuse-overlayfs"}' > /etc/docker/daemon.json
            log_info "DinD detected: configured fuse-overlayfs storage driver"
        fi
        log_success "docker" "docker repo"
        return 0
    fi
    log_error "docker" "docker repo"
    return 1
}

install_mobilint() {
    if dpkg -s mobilint-cli &>/dev/null; then
        local installed candidate
        installed=$(dpkg -s mobilint-cli 2>/dev/null | awk '/^Version:/{print $2}')
        candidate=$(apt-cache policy mobilint-cli 2>/dev/null | awk '/Candidate:/{print $2}')
        if [[ "$installed" == "$candidate" ]]; then
            log_skip "mobilint-cli ($installed)"
            return 0
        fi
        log_info "mobilint-cli $installed installed, but $candidate available"
    fi
    log_install "mobilint-cli" "mobilint repo"

    # Add GPG key
    DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates >/dev/null 2>&1
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://dl.mobilint.com/apt/gpg.pub -o /etc/apt/keyrings/mblt.asc 2>/dev/null
    chmod a+r /etc/apt/keyrings/mblt.asc

    # Add repo
    printf "%s\n" \
        "deb [signed-by=/etc/apt/keyrings/mblt.asc] https://dl.mobilint.com/apt stable multiverse" \
        "deb [signed-by=/etc/apt/keyrings/mblt.asc] https://dl.mobilint.com/apt $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}") multiverse" |
        tee /etc/apt/sources.list.d/mobilint.list >/dev/null

    apt-get update >/dev/null 2>&1
    if DEBIAN_FRONTEND=noninteractive apt-get install -y mobilint-cli >/dev/null 2>&1; then
        log_success "mobilint-cli" "mobilint repo"
        return 0
    fi
    log_error "mobilint-cli" "mobilint repo"
    return 1
}

install_kitty_magick() {
    # kitty: always run installer (handles updates natively)
    log_install "kitty" "installer script"
    if curl -L https://sw.kovidgoyal.net/kitty/installer.sh 2>/dev/null | sh /dev/stdin >/dev/null 2>&1; then
        log_success "kitty" "installer script"
    else
        log_error "kitty" "installer script"
    fi

    if luarocks --lua-version=5.1 show magick &>/dev/null; then
        log_skip "magick"
    else
        log_install "magick" "luarocks"
        if luarocks --lua-version=5.1 install magick >/dev/null 2>&1; then
            log_success "magick" "luarocks"
        else
            log_error "magick" "luarocks"
        fi
    fi

    install_by_apt "imagemagick"
    install_by_apt "libmagickwand-dev"
}

#####################################
# Summary Function
#####################################

print_summary() {
    echo
    log_section "Installation Summary"
    if [[ ${#FAILED_PACKAGES[@]} -eq 0 ]]; then
        echo -e "${GREEN}${BOLD}✓ All packages installed successfully!${NC}"
    else
        echo -e "${RED}${BOLD}✗ ${#FAILED_PACKAGES[@]} package(s) failed to install:${NC}"
        for pkg in "${FAILED_PACKAGES[@]}"; do
            echo -e "  ${RED}- $pkg${NC}"
        done
    fi
    echo
}

#####################################
# Main Function
#####################################

main() {
    # Print version configuration
    if declare -f print_version_info &>/dev/null; then
        print_version_info
    fi

    log_section "DNS Optimization"
    optimize_dns

    log_section "APT Repository Setup"
    apt-get update >/dev/null 2>&1
    install_by_apt "software-properties-common"
    install_by_apt "curl"
    add-apt-repository -y ppa:neovim-ppa/unstable >/dev/null 2>&1
    curl -s "https://deb.nodesource.com/setup_${VERSION_NODE:-20}.x" 2>/dev/null | bash >/dev/null 2>&1

    # WakeMeOps repository (provides glab)
    if ! grep -q "wakemeops" /etc/apt/sources.list.d/*.list 2>/dev/null; then
        log_install "wakemeops-repo" "script"
        if curl -sSL "https://raw.githubusercontent.com/upciti/wakemeops/main/assets/install_repository" 2>/dev/null | bash >/dev/null 2>&1; then
            log_success "wakemeops-repo" "script"
        else
            log_warn "wakemeops-repo" "Failed to add WakeMeOps repository"
        fi
    else
        log_skip "wakemeops-repo"
    fi

    # GitHub CLI repository: Ubuntu's own gh is years old (2.4.0 on 22.04), which
    # pushes people to a Homebrew gh that breaks with brew's glibc.
    if [[ ! -f /etc/apt/sources.list.d/github-cli.list ]]; then
        log_install "github-cli-repo" "apt"
        install -m 0755 -d /etc/apt/keyrings
        if curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
            -o /etc/apt/keyrings/githubcli-archive-keyring.gpg 2>/dev/null; then
            chmod a+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
            echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" |
                tee /etc/apt/sources.list.d/github-cli.list >/dev/null
            log_success "github-cli-repo" "apt"
        else
            log_warn "github-cli-repo" "Failed to add GitHub CLI repository"
        fi
    else
        log_skip "github-cli-repo"
    fi

    apt-get update >/dev/null 2>&1

    log_section "APT Packages"
    local apt_packages=(
        sudo python3-opencv aria2 gcc cmake libgl1 libglib2.0-0 g++ ccache nodejs
        unzip zip zsh ssh wget curl git htop rsync fzf
        libevent-dev ncurses-dev bison locales chafa pkg-config build-essential libreadline-dev ripgrep fd-find
        clang-format clang clangd llvm libclang-dev libclang1 libomp-dev gdb
        python3-venv bat duf jq gh glab mold fuse-overlayfs
    )
    for pkg in "${apt_packages[@]}"; do
        install_by_apt "$pkg"
    done

    log_section "Tmux"
    install_tmux

    log_section "Docker"
    install_docker

    log_section "Rust & Cargo"
    install_rust
    export PATH="$HOME/.cargo/bin:$PATH"

    log_section "Cargo Packages"
    install_by_cargo "tree-sitter-cli" true
    install_by_cargo "git-delta" false
    install_by_cargo "eza" false
    install_by_cargo "du-dust" false
    install_by_cargo "ast-grep" false
    
    log_section "Custom Tools"
    install_by_script "shfmt" "https://webi.sh/shfmt" \
        '[[ -f ~/.config/envman/PATH.env ]] && source ~/.config/envman/PATH.env'
    install_by_script "zoxide" "https://raw.githubusercontent.com/ajeetdsouza/zoxide/main/install.sh"
    install_by_script "bun" "https://bun.sh/install"

    log_section "Neovim"
    install_neovim

    log_section "Lua & Luarocks"
    install_lua
    install_luarocks

    log_section "Image Support (Kitty & Magick)"
    install_kitty_magick

    log_section "UV/Pip Setup"
    if command -v uv >/dev/null 2>&1; then
        log_skip "uv"
        uv self update >/dev/null 2>&1 || true
    else
        log_install "uv" "standalone installer"
        if curl -LsSf https://astral.sh/uv/install.sh 2>/dev/null | sh >/dev/null 2>&1; then
            log_success "uv" "standalone installer"
        else
            log_error "uv" "standalone installer"
        fi
    fi
    export PATH="$HOME/.local/bin:$PATH"

    log_section "Python Packages"
    install_by_uv "pynvim"
    install_by_uv "isort"
    install_by_uv "gpustat"
    install_by_uv "npustat" --editable "$HOME/.dotfiles/npustat"
    install_by_uv "pre-commit"
    install_by_uv "black"
    install_by_uv "jedi_language_server"
    install_by_uv "python-lsp-server"
    install_by_uv "pyright"
    install_by_uv "mobilint-qb-runtime"
    install_by_uv "pylatexenc"
    install_by_uv "jupyterlab"

    # log_section "VSCode C++ Tools"
    # install_vscode_cpptools

    log_section "Mobilint"
    install_mobilint

    print_summary
}

# Only run main when executed directly (not sourced)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
