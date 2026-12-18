#!/bin/bash
# shellcheck shell=bash
#
# lib/system.sh - Privileged and host-system actions
# -------------------------------------------------
# This module owns everything that touches the host system: the on-demand
# sudo wrapper (elevate), systemd unit control, writing under /etc/nebula,
# interface inspection, dependency handling and the installer/updater.
#
# Least-privilege rule for the whole project: nothing here runs as root
# unless a specific, unavoidable privileged action is requested. Every
# privileged call goes through elevate().

[[ -n "${NEBULA_MANAGER_SYSTEM_SOURCED:-}" ]] && return 0
NEBULA_MANAGER_SYSTEM_SOURCED=1

###################################################################
####################### Privilege helpers #########################
###################################################################

# are we effectively root already?
is_root() { [[ "${EUID:-$(id -u)}" -eq 0 ]]; }

# elevate <cmd> [args...]
# Runs the command directly when already root, otherwise via sudo. Before any
# password prompt it explains *why* privileges are needed (set ELEVATE_REASON,
# or use elevate_why) and shows the exact command being run. Prints a clear
# error if sudo is unavailable or fails.
elevate() {
    if (( $# == 0 )); then
        log_error "elevate() called without a command"
        return 2
    fi
    if is_root; then
        debug_print_cmd "$@"
        "$@"
        return $?
    fi
    if ! command -v sudo >/dev/null 2>&1; then
        log_error "This action requires root privileges, but 'sudo' is not installed."
        return 1
    fi
    debug_print_cmd sudo "$@"
    # Announce the reason + command when a password is likely required
    # (i.e. no cached credentials). Uses sudo -n so nothing is prompted here.
    if ! sudo -n true 2>/dev/null; then
        local why="${ELEVATE_REASON:-}"
        if [[ -n "$why" ]]; then
            log_warn "Administrator privileges required: ${BOLD}$why${RESET}"
        else
            log_warn "Administrator privileges required for: ${BOLD}$1${RESET}"
        fi
        # DEBUG=learn already printed the exact command above.
        debug_want learn || echo -e "    ${CYAN}command:${RESET} ${RESET}sudo $*" >&2
    fi
    if ! sudo "$@"; then
        log_error "Elevation failed (or was declined) for: sudo $*"
        return 1
    fi
    return 0
}

# elevate_why "<purpose>" <cmd> [args...]
# Same as elevate(), but states the purpose for the privilege request.
elevate_why() {
    local why="$1"; shift
    ELEVATE_REASON="$why" elevate "$@"
}

# path_requires_root <path>
# Returns 0 (true) when the nearest existing ancestor of <path> is not
# writable by the current user, i.e. the write needs elevation.
path_requires_root() {
    local target="$1" dir="$1" parent
    while [[ ! -e "$dir" ]]; do
        parent="$(dirname "$dir")"
        [[ "$parent" == "$dir" ]] && break   # reached the filesystem root
        dir="$parent"
    done
    [[ -e "$dir" ]] || return 0              # nothing exists yet -> most likely privileged
    is_root && return 1
    [[ ! -w "$dir" ]]
}

# ensure_dir <path> [mode]
# Creates <path> and any missing parents, elevating only when required.
ensure_dir() {
    local dir="$1" mode="${2:-}"
    if [[ -d "$dir" ]]; then
        [[ -n "$mode" ]] && safe_chmod "$mode" "$dir"
        return 0
    fi
    if path_requires_root "$dir"; then
        elevate mkdir -p "$dir" || return 1
    else
        mkdir -p "$dir" || { log_error "Failed to create directory: $dir"; return 1; }
    fi
    [[ -n "$mode" ]] && safe_chmod "$mode" "$dir"
    return 0
}

# chmod that elevates only if the current user cannot change the path
safe_chmod() {
    local mode="$1" path="$2"
    if [[ -e "$path" && -w "$path" ]] && ! is_root; then
        chmod "$mode" "$path" 2>/dev/null && return 0
    fi
    if path_requires_root "$path" || ! chmod "$mode" "$path" 2>/dev/null; then
        elevate chmod "$mode" "$path"
    fi
}

# need_root_for <path> : friendly guard used before privileged work.
need_root_for() {
    local path="$1"
    if path_requires_root "$path" && ! is_root && ! command -v sudo >/dev/null 2>&1; then
        log_error "Writing to '$path' requires root and 'sudo' is not available."
        return 1
    fi
    return 0
}

###################################################################
##################### Arch / packages / deps ######################
###################################################################

declare -gA PKG_BASE=(
  [awk]="gawk"
  [curl]="curl"
  [find]="findutils"
  [grep]="grep"
  [jq]="jq"
  [ping]="iputils-ping"
  [sed]="sed"
  [sudo]="sudo"
  [systemctl]="systemd"
  [tar]="tar"
  [wget]="wget"
  [yq]="yq"
  [sha256sum]="coreutils"
  [iperf3]="iperf3"
)
declare -gA PKG_RH_OVERRIDE=(
  [ping]="iputils"
)
# Arch/CachyOS package names that differ from the Debian defaults.
declare -gA PKG_ARCH_OVERRIDE=(
  [ping]="iputils"
  [whiptail]="libnewt"
  [yq]="go-yq"
)

# Function to detect architecture
detect_arch() {
    case "$(uname -m)" in
        x86_64) echo "amd64" ;;
        arm64|aarch64) echo "arm64" ;;
        *) echo -e "$(show_status 'error') Unsupported architecture" >&2; return 1 ;;
    esac
}

# detect_distro -> debian | redhat | arch | unknown
# Prefers /etc/os-release (covers Arch, CachyOS and other derivatives), then
# falls back to the classic marker files.
detect_distro() {
    local id="" id_like="" token
    if [[ -r /etc/os-release ]]; then
        id="$(awk -F= '/^ID=/{gsub(/"/,"",$2);print $2}' /etc/os-release 2>/dev/null)"
        id_like="$(awk -F= '/^ID_LIKE=/{gsub(/"/,"",$2);print $2}' /etc/os-release 2>/dev/null)"
    fi
    token="${id} ${id_like}"
    case "$token" in
        *cachyos*|*arch*)                              echo arch;   return 0 ;;
        *debian*|*ubuntu*|*mint*|*pop*)                echo debian; return 0 ;;
        *rhel*|*fedora*|*centos*|*rocky*|*almalinux*) echo redhat; return 0 ;;
    esac
    [[ -f /etc/arch-release ]]   && { echo arch;   return 0; }
    [[ -f /etc/debian_version ]] && { echo debian; return 0; }
    [[ -f /etc/redhat-release ]] && { echo redhat; return 0; }
    echo unknown
}

# install_cmd_for <distro> -> printable install command (may be empty)
install_cmd_for() {
    case "$1" in
        debian) echo "apt install" ;;
        redhat) echo "dnf install" ;;
        arch)   echo "pacman -S --needed" ;;
        *)      echo "" ;;
    esac
}

# Helper: resolve package for current distro
pkg_for() {
  local bin="$1" distro
  distro="$(detect_distro)"
  case "$distro" in
    redhat) [[ -n "${PKG_RH_OVERRIDE[$bin]:-}" ]]   && { printf '%s' "${PKG_RH_OVERRIDE[$bin]}";   return 0; } ;;
    arch)   [[ -n "${PKG_ARCH_OVERRIDE[$bin]:-}" ]] && { printf '%s' "${PKG_ARCH_OVERRIDE[$bin]}"; return 0; } ;;
  esac
  printf '%s' "${PKG_BASE[$bin]}"
}

# yq is used by the config/firewall editors and must be mikefarah's v4.
# The `yq` in the Ubuntu/Mint/Debian archives is the incompatible Python v3.
yq_is_v4() {
  command -v yq >/dev/null 2>&1 || return 1
  yq --version 2>/dev/null | grep -qiE 'mikefarah|version v?4\.'
}

require_yq_v4() {
  yq_is_v4 && return 0
  log_error "The config/firewall editor requires mikefarah yq v4."
  log_info "Fedora: 'sudo dnf install yq'  |  Arch/CachyOS: 'sudo pacman -S go-yq'"
  log_info "Ubuntu/Mint/Debian: install the upstream binary (docs/linux-distros.md)."
  return 1
}

# Function to check required packages. Returns 0 when nothing is missing (even
# on an unknown distro) and 1 only when required tools are actually absent.
check_dependencies() {
  [[ "${IGNORE_DEPENDENCY_CHECK:-false}" == true ]] && return 0
  local distro install_cmd
  distro="$(detect_distro)"
  install_cmd="$(install_cmd_for "$distro")"
  local missing=() bin pkg
  for bin in "${!PKG_BASE[@]}"; do
    # optional tools are not startup blockers
    [[ "$bin" == "iperf3" || "$bin" == "yq" ]] && continue
    command -v "$bin" &>/dev/null && continue
    pkg="$(pkg_for "$bin")"
    [[ " ${missing[*]} " == *" $pkg "* ]] || missing+=("$pkg")
  done
  if (( ${#missing[@]} )); then
    log_error "Missing dependencies:"
    printf '  - %s\n' "${missing[@]}" >&2
    if [[ -n "$install_cmd" ]]; then
      echo -e "\nInstall with:\n  ${YELLOW}sudo $install_cmd ${missing[*]}${RESET}" >&2
    else
      echo -e "\nInstall these with your distribution's package manager." >&2
    fi
    return 1
  fi
  return 0
}

###################################################################
####################### Nebula binary mgmt ########################
###################################################################

NEBULA_VERSION=""

# Path to the nebula binary: the configured bin_path if present, else $PATH.
nebula_bin() {
    local bin="${NEBULA_BIN_PATH:-/usr/local/bin}/nebula"
    [[ -x "$bin" ]] || bin="$(command -v nebula 2>/dev/null || true)"
    printf '%s' "$bin"
}

# Function to check installed version of Nebula
check_nebula_installed() {
    # Prefer the configured bin path, but fall back to whatever is on $PATH so a
    # distro-installed nebula (e.g. /usr/bin/nebula) is still recognised.
    local bin; bin="$(nebula_bin)"
    [[ -n "$bin" && -x "$bin" ]] || return 1
    debug_info "Nebula binary: $bin"
    NEBULA_VERSION="$(debug_run_quiet "$bin" --version | grep -i "version" | awk '{print $2}')"
    return 0
}

# Function to check nebula config file for errors
check_nebula_config() {
    local config_file="${1:-${NEBULA_DIR:-/etc/nebula}/config.yml}"
    local filter="${2:-}"
    # Optional: the real config path when config_file is an editable temp copy.
    local source_cfg="${3:-$config_file}"
    if [[ ! -f "$config_file" ]]; then
        log_error "Nebula config file not found at $config_file."
        return 1
    fi
    # The config is often owned by the service user (nobody); test a readable copy
    # (asking for elevation with the reason shown when needed).
    local r; r="$(readable_nebula_config "$config_file")" || r=""
    if [[ -z "$r" ]]; then
        log_error "Cannot read Nebula config at $config_file (permission denied)."
        log_info "Approve the temporary sudo read when prompted, or point NEBULA_LOCAL_CONFIG at a readable copy."
        return 1
    fi
    local cfg="$r" tmp=""
    [[ "$cfg" != "$config_file" ]] && tmp="$cfg"
    # Refresh the header cache from this successful read (keyed by the real path).
    _nebula_info_derive "$cfg" "$source_cfg" >/dev/null 2>&1 || true

    echo -e "$(show_status 'info') ${CYAN}Testing Nebula config: ${config_file}${RESET}"
    debug_explain "Running 'nebula -test -config' validates syntax and referenced files; the service is not restarted."
    local output status needed_elevation=0 tried_elevated=0
    [[ "$cfg" != "$config_file" ]] && needed_elevation=1

    # If the config itself could only be read via elevation, its key/cert files
    # are almost certainly service-owned too. Run the test elevated directly
    # when sudo credentials are already cached (the usual case right after the
    # read) instead of producing a predictable permission failure first.
    if (( needed_elevation )) && ! is_root && sudo -n true 2>/dev/null; then
        tried_elevated=1
        echo -e "$(show_status 'info') ${CYAN}Validating with temporary sudo (needs the key/cert files)...${RESET}"
        output="$(elevate_why "validate the Nebula config (reads its key/cert files)" \
            "$(nebula_bin)" -test -config "$config_file" 2>&1)"
        status=$?
    else
        # Print separately: command substitution captures stderr, which must stay
        # free of debug lines (it becomes the diagnostic output below).
        debug_print_cmd "$(nebula_bin)" -test -config "$cfg"
        output="$("$(nebula_bin)" -test -config "$cfg" 2>&1)"
        status=$?
    fi

    # A config readable without elevation can still reference service-owned
    # key/cert files; offer an elevated re-test rather than reporting a
    # misleading "invalid config".
    if (( status != 0 && !tried_elevated )) && grep -qiE 'permission denied|unable to read pki|open .*: permission denied' <<<"$output"; then
        local do_elev=0
        if is_root; then
            do_elev=0   # already root; the first run used the same privileges
        elif sudo -n true 2>/dev/null; then
            do_elev=1   # credentials are already cached (e.g. after the read)
        elif [[ "${NEBULA_NO_PROMPT:-0}" != 1 && -t 0 && -t 2 ]] && command -v sudo >/dev/null 2>&1; then
            local a
            read -rp "$(show_status 'question') The config's key/cert files are not readable. Run the test once with temporary sudo? [y/N]: " a
            [[ "$a" =~ ^[Yy] ]] && do_elev=1
        fi
        if (( do_elev )); then
            echo -e "$(show_status 'info') ${CYAN}Re-testing with temporary sudo (needs the key/cert files)...${RESET}"
            output="$(elevate_why "validate the Nebula config (reads its key/cert files)" \
                "$(nebula_bin)" -test -config "$config_file" 2>&1)"
            status=$?
        elif (( status != 0 )) && ! is_root; then
            log_info "The key/cert files are service-owned; approve the temporary sudo read in an interactive run, or grant read access to them."
        fi
    fi

    [[ -n "$tmp" ]] && rm -f "$tmp"
    if [[ $status -eq 0 ]]; then
        echo -e "$(show_status 'success') ${GREEN}Nebula config is valid${RESET} $(get_icon 'validate')"
        return 0
    fi
    log_error "Nebula config is invalid. Details:"
    if [[ "$filter" == "error" ]]; then
        echo "$output" | grep -Ei 'error|failed'
    else
        echo -e "    ${YELLOW}$output${RESET}"
    fi
    return 1
}

# Function to get the latest version from GitHub
get_latest_version() {
    local cache_file="/tmp/nebula_latest_version.cache"
    local cache_ttl=$((60 * 60))
    local now ts
    if [[ -f "$cache_file" ]]; then
        ts=$(stat -c %Y "$cache_file" 2>/dev/null)
        now=$(date +%s)
        if (( now - ts < cache_ttl )); then
            cat "$cache_file"
            return 0
        fi
    fi
    local latest_version
    latest_version=$(curl -s "$NEBULA_API_RELEASES_URL" | jq -r ".tag_name")
    latest_version=${latest_version#v}
    [[ -z "$latest_version" || "$latest_version" == "null" ]] && return 1
    echo -n "$latest_version" > "$cache_file"
    echo -n "$latest_version"
}

# Function to compare versions and ask if they want to update
check_for_nebula_update() {
    local installed_version="$NEBULA_VERSION"
    local latest_version
    latest_version="$(get_latest_version)" || { log_warn "Could not determine latest Nebula version."; return; }
    if [[ "$installed_version" == "$latest_version" ]]; then
        log_success "You already have the latest version of Nebula installed ($latest_version)"
    else
        echo -e "$(show_status 'info') ${YELLOW}A newer version of Nebula is available: $latest_version (Installed: $installed_version)${RESET}"
        read -p "$(show_status 'question') Do you want to update Nebula to the latest version? (y/n): " answer
        if [[ "$answer" == "y" ]]; then
            install_nebula "$latest_version"
        else
            IGNORE_NEBULA_UPDATE=true
            log_warn "Update canceled."
        fi
    fi
}

# Function to install a specific version of Nebula from official GitHub repo
install_nebula() {
    local latest_version="${1:-$(get_latest_version)}"
    local os="" arch tmp_dir="/tmp/nebula_install" download_url
    arch="$(detect_arch)" || return 1
    local first_install=false
    check_nebula_installed || first_install=true
    case "$OSTYPE" in
        linux-gnu*) os="linux" ;;
        darwin*) os="darwin" ;;
        msys*) os="windows"; arch="amd64.zip" ;;
        *) log_error "Unsupported OS."; return 1 ;;
    esac
    mkdir -p "$tmp_dir"
    cd "$tmp_dir" || { log_error "Failed to switch to $tmp_dir."; return 1; }
    download_url=$(curl -s "$NEBULA_API_RELEASES_URL" \
        | jq -r ".assets[] | select(.browser_download_url | contains(\"${os}\") and contains(\"${arch}\")) | .browser_download_url")
    if [ -z "$download_url" ]; then
        log_error "Failed to find a matching Nebula release."
        return 1
    fi
    log_info "Downloading Nebula version $latest_version from $download_url..."
    wget -q "$download_url" -O nebula.tar.gz || { log_error "Download failed."; return 1; }
    log_info "Extracting Nebula version $latest_version..."
    if [[ "$os" == "windows" ]]; then
        unzip nebula.tar.gz -d nebula || { log_error "Failed to extract."; return 1; }
    else
        tar -xzf nebula.tar.gz || { log_error "Failed to extract."; return 1; }
    fi
    if [[ ! -x "nebula" || ! -x "nebula-cert" ]]; then
        log_error "Nebula binaries are not executable or missing."
        return 1
    fi
    local backup_dir="/tmp/nebula-temp-backup"
    mkdir -p "$backup_dir"
    for binary in nebula nebula-cert; do
        if [[ -f "${NEBULA_BIN_PATH:-/usr/local/bin}/$binary" ]]; then
            cp "${NEBULA_BIN_PATH:-/usr/local/bin}/$binary" "$backup_dir/$binary.bak"
            log_info "Backed up $binary to $backup_dir/$binary.bak"
        fi
    done
    log_info "Installing Nebula version $latest_version..."
    elevate_why "install the Nebula binaries into ${NEBULA_BIN_PATH:-/usr/local/bin}" mv nebula nebula-cert "${NEBULA_BIN_PATH:-/usr/local/bin}" || { log_error "Failed to move binaries."; return 1; }
    elevate_why "make the Nebula binaries executable" chmod +x "${NEBULA_BIN_PATH:-/usr/local/bin}/nebula" "${NEBULA_BIN_PATH:-/usr/local/bin}/nebula-cert" \
        || { log_error "Failed to set executable permissions."; return 1; }
    if [[ -z "${AUTO_UPDATE:-}" ]]; then
        setup_nebula_config
        setup_nebula_service
    fi
    log_info "Cleaning up temporary files..."
    rm -rf "$tmp_dir"
    log_success "Nebula version $latest_version installed successfully."
    check_nebula_installed
    if [[ "$first_install" == false ]]; then
        restart_nebula_servers
        restore_nebula_backup_if_failed
    fi
    if [[ -z "${AUTO_UPDATE:-}" ]]; then
        banner
        top_header
        main_menu
    fi
}

# Function to restore backup of nebula/nebula-cert if failures happen on upgrade
restore_nebula_backup_if_failed() {
    local backup_dir="/tmp/nebula-temp-backup"
    local has_failure=false failure_flag
    for failure_flag in /tmp/nebula_failed_*; do
        [[ -e "$failure_flag" ]] || continue
        has_failure=true
        break
    done
    if [[ "$has_failure" == true ]]; then
        log_warn "One or more Nebula restarts failed. Restoring previous binaries..."
        for binary in nebula nebula-cert; do
            if [[ -f "$backup_dir/$binary.bak" ]]; then
                elevate mv "${NEBULA_BIN_PATH:-/usr/local/bin}/$binary" "/tmp/${binary}.old"
                elevate cp "$backup_dir/$binary.bak" "${NEBULA_BIN_PATH:-/usr/local/bin}/$binary"
                elevate chmod +x "${NEBULA_BIN_PATH:-/usr/local/bin}/$binary"
                log_success "Restored $binary from backup."
                elevate rm -rf "/tmp/${binary}.old"
            else
                log_error "Backup for $binary not found in $backup_dir"
            fi
        done
        restart_nebula_servers
    else
        log_success "No service failures detected. No need to restore."
    fi
}

# Function to auto update Nebula and restart all servers services
auto_update_nebula() {
    local latest_version
    latest_version="$(get_latest_version)" || { log_error "Could not determine latest Nebula version."; return 1; }
    check_nebula_installed
    if [[ "$NEBULA_VERSION" != "$latest_version" ]]; then
        log_info "Updating Nebula to version $latest_version..."
        install_nebula "$latest_version"
    else
        log_success "Nebula is already at the latest version ($latest_version)"
        return 0
    fi
}

# Function to remove Nebula with confirmation
remove_nebula() {
    echo -e -n "$(show_status 'question') ${RED}Are you sure you want to remove Nebula? This action cannot be undone.${RESET} (y/n): "
    read -p "" confirmation
    if [[ "$confirmation" != "y" ]]; then
        log_warn "Nebula removal canceled"
        return
    fi
    log_info "Removing Nebula..."
    if [[ -f "${NEBULA_BIN_PATH:-/usr/local/bin}/nebula" || -f "${NEBULA_BIN_PATH:-/usr/local/bin}/nebula-cert" ]]; then
        elevate_why "remove the Nebula binaries from ${NEBULA_BIN_PATH:-/usr/local/bin}" rm -f "${NEBULA_BIN_PATH:-/usr/local/bin}/nebula" "${NEBULA_BIN_PATH:-/usr/local/bin}/nebula-cert" \
        && log_success "Nebula removed successfully." \
        || log_error "Failed to remove Nebula binaries."
        remove_nebula_service
        return 0
    else
        log_warn "Nebula is not installed."
    fi
}

# Function to install this script (+ lib/) to bin_path
ensure_installed_to_bin_path() {
    local bindir="${NEBULA_BIN_PATH:-/usr/local/bin}"
    local target="$bindir/nebula-manager"
    local libbase="${NEBULA_MANAGER_LIB_BASE:-$(dirname "$bindir")/lib/nebula-manager}"
    local current_script current_lib
    current_script="$(readlink -f "$0")"
    current_lib="${MANAGER_ROOT:-$(dirname "$current_script")}/lib"

    if [[ "$current_script" == "$target" ]]; then
        log_info "Script is running from $target"
        read -p "$(show_status 'question') Do you want to remove it? [y/N]: " remove_answer
        case "$remove_answer" in
            [yY][eE][sS]|[yY])
                elevate rm -f "$target" && log_success "Removed $target" || log_error "Failed to remove $target"
                ;;
            *) log_info "Keeping installed script." ;;
        esac
        return 0
    fi

    if [[ -f "$target" ]]; then
        log_info "$target already exists but is not this script."
    else
        log_info "Script is not installed at $target"
    fi
    read -p "$(show_status 'question') Do you want to install this script there? [y/N]: " install_answer
    case "$install_answer" in
        [yY][eE][sS]|[yY])
            if [[ "${NEBULA_MANAGER_SINGLE_FILE:-0}" == "1" ]]; then
                # Single-file build: the script is the whole program.
                elevate mkdir -p "$bindir" || { log_error "Failed to create install directory."; return 1; }
                elevate cp "$current_script" "$target" && elevate chmod +x "$target" \
                    && log_success "Installed as $target" || log_error "Failed to install to $target"
            else
                elevate mkdir -p "$bindir" "$libbase/lib" || { log_error "Failed to create install directories."; return 1; }
                elevate cp "$current_script" "$target" && elevate chmod +x "$target" \
                    && log_success "Installed as $target" || log_error "Failed to install to $target"
                if [[ -d "$current_lib" ]]; then
                    elevate cp -r "$current_lib/." "$libbase/lib/" \
                        && log_success "Installed modules to $libbase/lib" || log_error "Failed to install modules"
                fi
                if [[ -f "$MANAGER_ROOT/VERSION" ]]; then
                    elevate cp "$MANAGER_ROOT/VERSION" "$libbase/VERSION" \
                        && log_success "Installed VERSION" || log_error "Failed to install VERSION"
                fi
            fi
            ;;
        *) log_info "Skipped installation." ;;
    esac
}

###################################################################
##################### systemd service control #####################
###################################################################
# TODO(pod): today we assume Nebula runs as a host systemd unit (as the
# original tool did). Some users run Nebula inside a container/pod; detect
# that (e.g. `podman ps` / `docker ps` matching nebula) and route
# start/stop/exec through the container runtime instead of systemctl.

# Function to check if the Nebula service is setup
check_nebula_service() {
    local svc="${NEBULA_SERVICE:-nebula.service}"; svc=$(basename "$svc")
    local state
    state=$(systemctl show -p LoadState --value "$svc" 2>/dev/null)
    if [[ "$state" == "loaded" ]]; then
        return 0
    fi
    state=$(systemctl --user show -p LoadState --value "$svc" 2>/dev/null)
    [[ "$state" == "loaded" ]] && return 0
    return 1
}

# Function to set up /etc/nebula and download config.yml template
setup_nebula_config() {
    local config_file="${NEBULA_DIR}/config.yml"
    if [ ! -d "$NEBULA_DIR" ]; then
        log_info "Creating $NEBULA_DIR directory..."
        ensure_dir "$NEBULA_DIR" || { log_error "Failed to create $NEBULA_DIR."; return 1; }
    fi
    if [ ! -f "$config_file" ]; then
        log_info "Downloading Nebula config.yml template..."
        ensure_dir "$(dirname "$config_file")"
        if path_requires_root "$config_file"; then
            elevate wget -q "$NEBULA_TEMPLATE_URL" -O "$config_file" || { log_error "Failed to download config.yml."; return 1; }
        else
            wget -q "$NEBULA_TEMPLATE_URL" -O "$config_file" || { log_error "Failed to download config.yml."; return 1; }
        fi
    else
        log_info "config.yml already exists in $NEBULA_DIR. Skipping template download."
    fi
    safe_chmod 755 "$NEBULA_DIR"
    safe_chmod 644 "$config_file"
    log_success "Nebula configuration setup complete."
}

# Resolve the systemd unit file path for $NEBULA_SERVICE, accepting either an
# absolute path (as in the bundled template) or a bare unit name (as emitted by
# `import`). Bare names map under /etc/systemd/system so we never write a unit
# file into the current working directory.
resolve_service_path() {
    local s="${NEBULA_SERVICE:-nebula.service}"
    if [[ "$s" == */* ]]; then printf '%s' "$s"; else printf '%s' "/etc/systemd/system/$s"; fi
}

# Function to set up Nebula systemd service
setup_nebula_service() {
    local service_path; service_path="$(resolve_service_path)"
    local service_name; service_name=$(basename "$service_path")
    local service_template_url="https://raw.githubusercontent.com/slackhq/nebula/refs/heads/master/examples/service_scripts/nebula.service"
    local nebula_config_path="${NEBULA_DIR}/config.yml"
    if check_nebula_service; then
        log_info "Nebula service already exists. Skipping installation."
        return
    fi
    log_info "Downloading Nebula service file..."
    ensure_dir "$(dirname "$service_path")"
    if path_requires_root "$service_path"; then
        elevate wget -q "$service_template_url" -O "$service_path" || { log_error "Failed to download nebula.service file."; return 1; }
        elevate sed -i "s|/etc/nebula/config.yml|${nebula_config_path}|g" "$service_path"
        elevate chmod 644 "$service_path"
    else
        wget -q "$service_template_url" -O "$service_path" || { log_error "Failed to download nebula.service file."; return 1; }
        sed -i "s|/etc/nebula/config.yml|${nebula_config_path}|g" "$service_path"
        chmod 644 "$service_path"
    fi
    elevate systemctl daemon-reload
    log_info "Enabling Nebula service...(${YELLOW}$service_name${CYAN})${RESET}"
    elevate systemctl enable "$service_name" >/dev/null 2>&1 || { log_error "Failed to enable $service_name"; return; }
    log_warn "Please configure Nebula config file before starting service."
    echo -e "    ${BOLD}${CYAN}Config File:${RESET} ${NEBULA_DIR}/config.yml"
    echo -e "    To start the service go to ${ORANGE}Maintenance${RESET} > ${ORANGE}Toggle Nebula Service${RESET}"
}

# Function to remove Nebula systemd service
remove_nebula_service() {
    local service_name; service_name=$(basename "${NEBULA_SERVICE:-nebula.service}")
    if check_nebula_service; then
        echo -e -n "$(show_status 'question') ${RED}Nebula service found ($service_name). Disable and remove it?${RESET} (y/n): "
        read -p "" confirm
        [[ "$confirm" != "y" ]] && { log_info "Service removal canceled."; return; }
        log_info "Stopping and removing Nebula service..."
        for action in stop disable; do
            elevate systemctl "$action" "$service_name" >/dev/null 2>&1 || log_error "Failed to $action $service_name"
        done
        elevate rm -f "$(resolve_service_path)" && elevate systemctl daemon-reload >/dev/null 2>&1 \
            && log_success "Nebula service ($service_name) successfully removed" \
            || log_error "Failed to remove Nebula service file"
    else
        log_info "No Nebula service found. Nothing to remove"
    fi
}

# Function to restart service with a prompt before doing so
restart_service_prompt() {
    local service_name; service_name=$(basename "${NEBULA_SERVICE:-nebula.service}")
    read -p "$(show_status 'question') Do you want to restart the $service_name? (y/n): " confirm
    if [[ "$confirm" == "y" ]]; then
        if ! check_nebula_config "${NEBULA_DIR}/config.yml"; then
            return
        fi
        log_info "Restarting $service_name service..."
        elevate systemctl restart "$service_name" --no-block
        for _ in {1..10}; do
            systemctl is-active --quiet "$service_name" && { log_success "Nebula service restarted successfully"; return; }
            sleep 1
        done
        log_error "Failed to restart Nebula service"
    else
        log_error "Nebula service restart canceled"
    fi
}

# Function to restart all enabled Nebula servers
restart_nebula_servers() {
    debug_explain "Restarting the configured Nebula services; existing tunnels reconnect."
    rm -f /tmp/nebula_failed_*
    local -a servers
    mapfile -t servers < <(
        awk '
            { sub(/\r$/, ""); gsub(/^[ \t]+|[ \t]+$/, "") }
            /^[[:space:]]*#/ { next }
            { sub(/[[:space:]]*#.*$/, "") }
            /^[[:space:]]*$/ { next }
            /^\[server\.[^]]+\][[:space:]]*$/ {
                line = $0
                sub(/^\[server\./, "", line)
                sub(/\][[:space:]]*$/, "", line)
                server = line
                next
            }
            /^[[:space:]]*enabled[[:space:]]*=[[:space:]]*true[[:space:]]*$/ {
                if (server != "") print server
            }
        ' "$SERVER_CONF"
    )

    local server
    for server in "${servers[@]}"; do
        local SERVER_NAME_TEMP="$server" NEBULA_SERVICE_TEMP NEBULA_DIR_TEMP
        eval "$(
            awk -F= -v s="server.$SERVER_NAME_TEMP" '
                { sub(/\r$/, ""); gsub(/^[ \t]+|[ \t]+$/, "") }
                /^[[:space:]]*#/ { next }
                { sub(/[[:space:]]*#.*$/, "") }
                /^[[:space:]]*$/ { next }
                /^\[server\.[^]]+\]/ {
                    in_server = ($0 == "[" s "]"); next
                }
                in_server && NF == 2 {
                    gsub(/^[ \t]+|[ \t]+$/, "", $1)
                    gsub(/^[ \t]+|[ \t]+$/, "", $2)
                    key = "NEBULA_TEMP_" toupper($1)
                    gsub("-", "_", key)
                    printf "%s=\"%s\"; export %s\n", key, $2, key
                }
            ' "$SERVER_CONF"
        )"
        NEBULA_SERVICE_TEMP="${NEBULA_TEMP_SERVICE:-$GLOBAL_SERVICE}"
        NEBULA_DIR_TEMP="${NEBULA_TEMP_DIR:-$GLOBAL_DIR}"
        local serviceName; serviceName=$(basename "$NEBULA_SERVICE_TEMP")

        if ! check_nebula_config "$NEBULA_DIR_TEMP/config.yml" "error"; then
            touch "/tmp/nebula_failed_${SERVER_NAME_TEMP}"
            continue
        fi
        printf "    ${BOLD}Restarting service for %-20s...${RESET} " "$SERVER_NAME_TEMP"
        if elevate_why "restart the Nebula service ($serviceName)" systemctl restart "$serviceName" &>/dev/null && systemctl is-active --quiet "$serviceName"; then
            echo -e "${GREEN}Success${RESET}"
            declare -F dns_reapply_after_restart >/dev/null && dns_reapply_after_restart
        else
            touch "/tmp/nebula_failed_${SERVER_NAME_TEMP}"
            echo -e "${RED}Failed${RESET}"
        fi
    done
}

# Function to toggle the Nebula service
toggle_nebula_service() {
    local service_name; service_name=$(basename "$NEBULA_SERVICE")
    debug_explain "Toggling the Nebula systemd service ($service_name); running tunnels reconnect."
    check_nebula_config "$NEBULA_DIR/config.yml" || return
    local cur; systemctl is-active --quiet "$service_name" && cur=active || cur=inactive
    log_info "Current state: ${YELLOW}${cur}${RESET}"
    local action target new
    if [[ $cur == active ]]; then action=stop; target=inactive; else action=start; target=active; fi
    echo -ne "$(show_status 'question') ${CYAN}Do you want to ${YELLOW}${action}${CYAN} the service? [y/N]: ${RESET}"
    read -r r
    [[ $r =~ ^[Yy]$ ]] || { log_info "Canceled."; return; }
    if [[ $action == start ]]; then
        elevate_why "start the Nebula service ($service_name)" systemctl start "$service_name" --no-block
    else
        elevate_why "stop the Nebula service ($service_name)" systemctl stop "$service_name"
    fi
    for _ in {1..10}; do
        systemctl is-active --quiet "$service_name" && new=active || new=inactive
        [[ $new == "$target" ]] && break
        sleep 1
    done
    show_system_info
    [[ $new == "$target" ]] || { log_warn "Did not reach expected state '${target}'."; return 1; }
}

# Function to print service status with color
print_service_status() {
    local service_name="$1"
    local status color
    status=$(systemctl is-active "$service_name" 2>/dev/null)
    case "$status" in
        active)        color="${GREEN}" ;;
        activating)    color="${YELLOW}" ;;
        inactive)      color="${GRAY}" ;;
        deactivating)  color="${GRAY}" ;;
        failed)        color="${RED}" ;;
        *)             color="${MAGENTA}" ;;
    esac
    echo -e "${color}${status^}${RESET}"
}

# Interface helpers -------------------------------------------------
iface_from_config() {
    local config_file="$1"
    awk -F: '/^[[:space:]]*dev[[:space:]]*:/ {gsub(/\r|\n/,"",$2);gsub(/^[ \t]+|[ \t]+$/,"",$2);print $2;exit}' "$config_file" 2>/dev/null
}

iface_ip() {
    local iface="$1"
    [[ -z "$iface" ]] && return 1
    ip -o -4 addr show "$iface" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1
}

iface_is_up() {
    local iface="$1"
    [[ -z "$iface" ]] && return 1
    local link_out addr_out
    link_out="$(ip -o link show "$iface" 2>/dev/null)"
    addr_out="$(ip -o -4 addr show dev "$iface" 2>/dev/null)"
    [[ -n "$link_out" && ( "$link_out" == *UP* || -n "$addr_out" ) ]]
}

# Read a Nebula config file. Files under /etc/nebula are frequently owned by
# the service user (e.g. nobody) and unreadable without elevation, so fall back
# to a passwordless elevated read when possible. Prints nothing on failure.
read_nebula_config() {
    local config_file="$1"
    [[ -f "$config_file" ]] || return 1
    if [[ -r "$config_file" ]]; then
        cat "$config_file"
        return 0
    fi
    if is_root || sudo -n true 2>/dev/null; then
        elevate cat "$config_file" 2>/dev/null && return 0
    fi
    # Unreadable and no cached credentials: ask before prompting for a password
    # (skipped when NEBULA_NO_PROMPT=1, e.g. during menu-state detection).
    # Use /dev/tty when stdin is redirected (some callers loop over a process
    # substitution), so the prompt is still reachable.
    if [[ "${NEBULA_NO_PROMPT:-0}" != 1 ]] && command -v sudo >/dev/null 2>&1 \
        && { [[ -t 2 ]] || [[ -r /dev/tty ]]; }; then
        local a="" q
        q="$(show_status 'question') ${config_file} is service-owned and not readable. Read it once with temporary sudo? [y/N]: "
        # Ask on the terminal even when stderr is redirected (bundle creation and
        # other batch paths send stderr to a log; an invisible prompt would look
        # like a hang).
        if [[ -t 2 ]]; then
            read -rp "$q" a
        elif [[ -r /dev/tty ]]; then
            printf '%s' "$q" > /dev/tty
            IFS= read -r a < /dev/tty || a=""
        else
            return 1
        fi
        if [[ "$a" =~ ^[Yy] ]]; then
            # Keep sudo's own password prompt visible for the same reason.
            if [[ ! -t 2 && -r /dev/tty ]]; then
                sudo -v < /dev/tty > /dev/tty 2>&1 || return 1
            fi
            elevate_why "read the Nebula service config $config_file" cat "$config_file" && return 0
        fi
    fi
    return 1
}

# Materialise a readable copy of a possibly-privileged config file. Echoes the
# original path when readable, or a temp-file path the caller must delete.
readable_nebula_config() {
    local config_file="$1" tmp
    [[ -f "$config_file" ]] || return 1
    if [[ -r "$config_file" ]]; then printf '%s\n' "$config_file"; return 0; fi
    tmp="$(mktemp)"
    if read_nebula_config "$config_file" > "$tmp" && [[ -s "$tmp" ]]; then
        printf '%s\n' "$tmp"; return 0
    fi
    rm -f "$tmp"; return 1
}

###################################################################
############### Nebula config-derived info cache ##################
###################################################################
# The Nebula config is commonly owned by the service user (e.g. nobody) and is
# not readable by us. Cache the few values the startup header needs in a
# user-owned file, so later runs show them without needing sudo. The cache is
# refreshed whenever the config is read (import, diag, validate) or readable.

nebula_info_cache_file() {
    printf '%s' "${XDG_CACHE_HOME:-$HOME/.cache}/nebula-manager/system-info"
}

# _nebula_info_save <source_config> <tun> <bind_host> <bind_port> <is_lh>
#                   [lh_hosts] [static_hosts]
_nebula_info_save() {
    local cfg="$1" tun="$2" host="$3" port="$4" is_lh="$5"
    local lh_hosts="${6:-}" static_hosts="${7:-}"
    local f; f="$(nebula_info_cache_file)"
    mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
    {
        printf 'config=%s\n'    "$cfg"
        printf 'tun=%s\n'       "$tun"
        printf 'bind_host=%s\n' "$host"
        printf 'bind_port=%s\n' "$port"
        printf 'is_lh=%s\n'     "$is_lh"
        [[ -n "$lh_hosts" ]] && printf 'lh_hosts=%s\n' "$lh_hosts"
        [[ -n "$static_hosts" ]] && printf 'static_hosts=%s\n' "$static_hosts"
    } > "$f" 2>/dev/null || return 0
}

# _nebula_info_load : populate NEBULA_INFO_* from the cache; 1 if absent/empty.
_nebula_info_load() {
    local f; f="$(nebula_info_cache_file)"
    [[ -f "$f" ]] || return 1
    NEBULA_INFO_CONFIG="" NEBULA_INFO_TUN="" NEBULA_INFO_BIND_HOST=""
    NEBULA_INFO_BIND_PORT="" NEBULA_INFO_IS_LH=""
    NEBULA_INFO_LH_HOSTS="" NEBULA_INFO_STATIC_HOSTS=""
    local k v
    while IFS='=' read -r k v; do
        case "$k" in
            config)       NEBULA_INFO_CONFIG="$v" ;;
            tun)          NEBULA_INFO_TUN="$v" ;;
            bind_host)    NEBULA_INFO_BIND_HOST="$v" ;;
            bind_port)    NEBULA_INFO_BIND_PORT="$v" ;;
            is_lh)        NEBULA_INFO_IS_LH="$v" ;;
            lh_hosts)     NEBULA_INFO_LH_HOSTS="$v" ;;
            static_hosts) NEBULA_INFO_STATIC_HOSTS="$v" ;;
        esac
    done < "$f" 2>/dev/null
    [[ -n "$NEBULA_INFO_TUN" || -n "$NEBULA_INFO_BIND_PORT" || -n "$NEBULA_INFO_IS_LH" ]]
}

# _nebula_info_fresh <config_file> : cache is for THIS config and not older.
_nebula_info_fresh() {
    local cfg="$1" f; f="$(nebula_info_cache_file)"
    [[ -f "$f" ]] || return 1
    local cached_cfg
    cached_cfg="$(awk -F= '$1 == "config" { sub(/^config=/, ""); print; exit }' "$f" 2>/dev/null)"
    [[ "$cached_cfg" == "$cfg" ]] || return 1
    [[ -f "$cfg" ]] || return 0
    local ctm mtm
    ctm="$(stat -c %Y "$cfg" 2>/dev/null)" || return 0
    mtm="$(stat -c %Y "$f" 2>/dev/null)" || return 1
    (( mtm >= ctm ))
}

# Count entries in lighthouse.hosts (inline or list form).
_nebula_count_lh_hosts() {
    awk '
        { sub(/\r$/, "") }
        /^[[:space:]]*#/ { next }
        /^[^[:space:]]/ { inlh = ($0 ~ /^lighthouse:[[:space:]]*$/); inhosts=0; next }
        !inlh { next }
        /^[[:space:]]*hosts:[[:space:]]*\[/ {
            line=$0; sub(/.*\[/, "", line); sub(/\].*/, "", line)
            n=split(line, a, ",")
            for (i=1; i<=n; i++) {
                v=a[i]; gsub(/"/, "", v); gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
                sub(/[[:space:]]*#.*$/, "", v)
                if (v != "") c++
            }
            inhosts=0; next
        }
        /^[[:space:]]*hosts:[[:space:]]*$/ { inhosts=1; next }
        /^[[:space:]]*[A-Za-z_]+[[:space:]]*:/ { inhosts=0 }
        inhosts && /^[[:space:]]*-[[:space:]]*/ {
            v=$0; sub(/^[[:space:]]*-[[:space:]]*/, "", v); gsub(/"/, "", v)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", v); sub(/[[:space:]]*#.*$/, "", v)
            if (v != "") c++
        }
        END { print c+0 }' "$1" 2>/dev/null
}

# Count static_host_map keys (enough to tell whether an endpoint is configured).
_nebula_count_static_hosts() {
    awk '
        { sub(/\r$/, "") }
        /^[[:space:]]*#/ { next }
        /^[^[:space:]]/ { insec = ($0 ~ /^static_host_map:[[:space:]]*$/); next }
        !insec { next }
        /^[[:space:]]*"?[0-9A-Fa-f:.]+"?[[:space:]]*:/ { c++ }
        END { print c+0 }' "$1" 2>/dev/null
}

# Warn when a readable/cached client config is missing the settings needed to
# reach a lighthouse. "Unknown" counts (old cache) are not guessed at.
_nebula_warn_missing_network() {
    local is_lh="$1" lh_hosts="$2" static_hosts="$3" cfg="$4"
    [[ "$is_lh" == "true" ]] && return 0
    [[ -z "$lh_hosts" && -z "$static_hosts" ]] && return 0
    local -a miss=()
    if [[ "$static_hosts" =~ ^[0-9]+$ ]] && (( static_hosts == 0 )); then miss+=("static_host_map"); fi
    if [[ "$lh_hosts" =~ ^[0-9]+$ ]] && (( lh_hosts == 0 )); then miss+=("lighthouse.hosts"); fi
    (( ${#miss[@]} )) || return 0
    local joined; joined="$(printf '%s, ' "${miss[@]}")"; joined="${joined%, }"
    echo -e "$(show_status 'warning') ${BOLD}${YELLOW}Config:${RESET} ${YELLOW}missing ${joined} in ${cfg}${RESET}"
    echo -e "    ${GRAY}A client needs a lighthouse overlay IP and its public host:port; edit the config or use a client bundle.${RESET}"
}

# The config exists but could not be read (or is absent): say so at startup
# instead of silently showing only a guessed interface.
_nebula_unverified_config_note() {
    local cfg="$1"
    [[ -n "$cfg" && -n "${NEBULA_DIR:-}" ]] || return 0
    if [[ -f "$cfg" ]]; then
        echo -e "$(show_status 'warning') ${BOLD}${YELLOW}Config:${RESET} ${YELLOW}$cfg not readable - lighthouse/static_host_map not verified${RESET}"
    else
        echo -e "$(show_status 'warning') ${BOLD}${YELLOW}Config:${RESET} ${YELLOW}$cfg not found - lighthouse/static_host_map not configured${RESET}"
    fi
    echo -e "    ${GRAY}choose Diagnostics or Configuration > Validate Config to authorize a one-time read.${RESET}"
}

# _nebula_info_derive <readable_config> [source_config] : parse the values,
# refresh the cache, and print "tun|bind_host|bind_port|is_lh|lh_hosts|static_hosts".
# source_config is the real config path (the first arg may be a temporary,
# readable copy); the cache must be keyed by the real path.
_nebula_info_derive() {
    local cfg="$1" src="${2:-$1}"
    local tun host port is_lh lh_hosts static_hosts
    tun="$(iface_from_config "$cfg")"
    host="$(awk '/listen:/,/port:/{if($1~/^host:/){gsub(/\r|\n|"/,"",$2);print $2}}' "$cfg")"
    port="$(awk '/listen:/,/port:/{if($1~/^port:/){gsub(/\r|\n|"/,"",$2);print $2}}' "$cfg")"
    [[ -z "$host" ]] && host="0.0.0.0"
    if [[ -z "$port" || "$port" == "0" ]]; then
        local _p _s
        read -r _p _s _ < <(resolve_listen_port "$cfg")
        [[ -n "$_p" ]] && port="$_p"
    fi
    if grep -q '^ *am_lighthouse: true' "$cfg"; then is_lh="true"; else is_lh="false"; fi
    lh_hosts="$(_nebula_count_lh_hosts "$cfg")"
    static_hosts="$(_nebula_count_static_hosts "$cfg")"
    _nebula_info_save "$src" "$tun" "$host" "$port" "$is_lh" "$lh_hosts" "$static_hosts"
    printf '%s|%s|%s|%s|%s|%s' "$tun" "$host" "$port" "$is_lh" "$lh_hosts" "$static_hosts"
}

# Guess the Nebula TUN interface/address from the system (no config needed).
_nebula_iface_guess() {
    command -v ip >/dev/null 2>&1 || return 1
    ip -o -4 addr show 2>/dev/null | awk '
        $2 ~ /^nebula/ && $3 == "inet" { print $2 " " $4; exit }'
}

# Function to show system information related to the Nebula service
show_system_info() {
    local service_name; service_name=$(basename "${NEBULA_SERVICE:-nebula.service}")
    local nebula_config="${NEBULA_DIR:-}/config.yml"

    if ! systemctl is-active --quiet "$service_name"; then
        if check_nebula_installed; then
            echo -e "$(show_status 'error') ${BOLD}${YELLOW}Service: ${RESET}Not Running ($(print_service_status "$service_name"))"
        fi
        return 0
    fi

    echo -e "$(show_status 'success') ${BOLD}${YELLOW}Service: ${RESET}$(print_service_status "$service_name")"
    echo -e "$(show_status 'success') ${BOLD}${YELLOW}Uptime:${RESET} $(date -ud@$(($(date +%s) - $(date -d"$(systemctl show "$service_name" --property=ActiveEnterTimestamp | cut -d'=' -f2)" +%s))) +%T | awk -F: '{print $1" hrs, "$2" min, "$3" sec"}')"

    local tun="" host="" port="" is_lh="" lh_hosts="" static_hosts="" src=""

    # 1) A readable config: use it live and refresh the cache.
    if [[ -n "${NEBULA_DIR:-}" && -f "$nebula_config" && -r "$nebula_config" ]]; then
        local derived; derived="$(_nebula_info_derive "$nebula_config")"
        IFS='|' read -r tun host port is_lh lh_hosts static_hosts <<< "$derived"
        src="live"
    # 2) Otherwise a fresh cache avoids any privileged read (and any sudo prompt).
    elif _nebula_info_fresh "$nebula_config" && _nebula_info_load; then
        tun="$NEBULA_INFO_TUN"; host="$NEBULA_INFO_BIND_HOST"
        port="$NEBULA_INFO_BIND_PORT"; is_lh="$NEBULA_INFO_IS_LH"; src="cache"
        lh_hosts="$NEBULA_INFO_LH_HOSTS"; static_hosts="$NEBULA_INFO_STATIC_HOSTS"
    # 3) A stale cache is still better than nothing, but only for the same config
    #    (multi-server safety: never show another server's values).
    elif _nebula_info_load && [[ "$NEBULA_INFO_CONFIG" == "$nebula_config" ]]; then
        tun="$NEBULA_INFO_TUN"; host="$NEBULA_INFO_BIND_HOST"
        port="$NEBULA_INFO_BIND_PORT"; is_lh="$NEBULA_INFO_IS_LH"; src="cache"
        lh_hosts="$NEBULA_INFO_LH_HOSTS"; static_hosts="$NEBULA_INFO_STATIC_HOSTS"
    fi

    if [[ -n "$tun" || -n "$port" || -n "$is_lh" ]]; then
        local ip_addr; ip_addr="$(iface_ip "$tun" 2>/dev/null || true)"
        local note=""
        [[ "$src" == "cache" ]] && note=" ${GRAY}[cached]${RESET}"
        echo -e "$(show_status 'success') ${BOLD}${YELLOW}Network:${RESET} ${ip_addr:-?} - ${tun:-?} (${host:-?}:${port:-?})$note"
        echo -e -n "$(show_status 'success') ${BOLD}${YELLOW}State:${RESET} "
        [[ "$is_lh" == "true" ]] && echo -e "Lighthouse" || echo -e "Client"
        _nebula_warn_missing_network "$is_lh" "$lh_hosts" "$static_hosts" "$nebula_config"
        return 0
    fi

    # 4) Last resort: guess the interface/IP from the system (no config needed).
    local guess; guess="$(_nebula_iface_guess)"
    if [[ -n "$guess" ]]; then
        local gif="${guess%% *}" gip="${guess#* }"
        echo -e "$(show_status 'success') ${BOLD}${YELLOW}Network:${RESET} ${gip%%/*} - $gif ${GRAY}(port not shown; see Diagnostics)${RESET}"
        _nebula_unverified_config_note "$nebula_config"
        return 0
    fi

    # 5) Nothing available: a notice (not an error) pointing at the in-app action.
    echo -e "$(show_status 'info') ${BOLD}${YELLOW}Network:${RESET} ${GRAY}not shown yet${RESET}"
    _nebula_unverified_config_note "$nebula_config"
    return 0
}

###################################################################
############################## cron ###############################
###################################################################

cron_add() {
    echo -e "$(show_status 'info') ${CYAN}Choose how often to run the Nebula auto-update:${RESET}"
    echo -e "  ${YELLOW}1${RESET}) At boot (${CYAN}@reboot${RESET})"
    echo -e "  ${YELLOW}2${RESET}) Hourly"
    echo -e "  ${YELLOW}3${RESET}) Daily"
    echo -e "  ${YELLOW}4${RESET}) Custom crontab expression"
    read -rp "$(show_status 'question') Enter choice [1-4]: " choice
    local cron_schedule
    case "$choice" in
        1) cron_schedule="@reboot" ;;
        2) cron_schedule="0 * * * *" ;;
        3) cron_schedule="0 0 * * *" ;;
        4) read -rp "$(show_status 'question') Enter custom cron expression: " cron_schedule ;;
        *) log_error "Invalid choice. Aborting."; return 1 ;;
    esac
    local cron_line="$cron_schedule $AUTO_UPDATE_CMD" tmp
    tmp=$(mktemp)
    crontab -l 2>/dev/null > "$tmp" || touch "$tmp"
    if grep -Fq "$AUTO_UPDATE_CMD" "$tmp"; then
        log_warn "Cron entry already exists."
        rm -f "$tmp"
        return 0
    fi
    if [[ -s "$tmp" && -n $(tail -n 1 "$tmp") ]]; then
        echo "" >> "$tmp"
    fi
    { echo "$CRON_COMMENT"; echo "$cron_line"; } >> "$tmp"
    crontab "$tmp"
    rm -f "$tmp"
    log_success "Cron entry added with schedule: ${CYAN}$cron_schedule${RESET}"
}

cron_remove() {
    local tmp
    tmp=$(mktemp)
    crontab -l 2>/dev/null > "$tmp" || touch "$tmp"
    if grep -qF "$CRON_COMMENT" "$tmp"; then
        sed -i "/$(printf '%q' "$CRON_COMMENT")/,+1d" "$tmp"
        crontab "$tmp"
        log_success "Cron entry removed."
    else
        log_warn "No matching cron entry found."
    fi
    rm -f "$tmp"
}

cron_status() {
    if crontab -l 2>/dev/null | grep -qF "$CRON_COMMENT"; then
        log_success "Cron entry for auto-update is present."
    else
        log_warn "Cron entry for auto-update is NOT present."
    fi
}

auto_update_cron_menu() {
    show_menu_header "$MENU_PATH" "Maintenance" "Auto-Update Scheduler"
    echo -e "${ORANGE}Automatically checks for new Nebula releases and updates the installed version if needed.${RESET}"
    echo -e "${BOLD}Cron Job:${RESET} ${YELLOW}$SCRIPT_PATH --auto-update-nebula${RESET}"
    local status_msg cron_present
    if crontab -l 2>/dev/null | grep -qF "$CRON_COMMENT"; then
        status_msg="${GREEN}✔ Present${RESET}"; cron_present=true
    else
        status_msg="${RED}✘ Not Present${RESET}"; cron_present=false
    fi
    echo -e "${BOLD}Cron Status:${RESET} $status_msg"
    local menu_index=1 option_add option_remove option_status option_back
    if [[ "$cron_present" == false ]]; then
        echo -e "        ${BOLD}${YELLOW}${menu_index}.${RESET} $(get_icon 's_success')Add Auto-Update Cron Job"
        option_add=$menu_index; ((menu_index++))
    fi
    if [[ "$cron_present" == true ]]; then
        echo -e "        ${BOLD}${YELLOW}${menu_index}.${RESET} $(get_icon 's_error')Remove Auto-Update Cron Job"
        option_remove=$menu_index; ((menu_index++))
    fi
    echo -e "        ${YELLOW}${BOLD}${menu_index}.${RESET} i Show Cron Status"
    option_status=$menu_index; ((menu_index++))
    echo -e "        ${YELLOW}${BOLD}${menu_index}.${RESET} $(get_icon 'back')${BOLD}Go Back${RESET}"
    option_back=$menu_index
    read -rp "$(show_status 'question') Choose an option [1-$menu_index]: " choice
    case "$choice" in
        $option_add) cron_add ;;
        $option_remove) cron_remove ;;
        $option_status) cron_status ;;
        $option_back) return ;;
        *) log_error "Invalid option." ;;
    esac
    auto_update_cron_menu
}

###################################################################
#################### Config loaders / selection ###################
###################################################################

# System-wide config location (only used when it already exists).
: "${SYSTEM_SERVER_CONF:=/etc/nebula/nebula-manager.conf}"

# Resolve the nebula-manager.conf path (least privilege):
#   --config / $NEBULA_MANAGER_CONF  ->  existing /etc config  ->  per-user config
# The per-user default means a first run never needs root just to get a config.
resolve_server_conf() {
    if [[ -n "${CONF_OVERRIDE:-}" ]]; then
        debug_info "config: --config/NEBULA_MANAGER_CONF -> $CONF_OVERRIDE"
        printf '%s' "$CONF_OVERRIDE"; return 0
    fi
    if [[ -f "$SYSTEM_SERVER_CONF" ]]; then
        debug_info "config: using existing system config -> $SYSTEM_SERVER_CONF"
        printf '%s' "$SYSTEM_SERVER_CONF"; return 0
    fi
    debug_info "config: per-user default -> ${XDG_CONFIG_HOME:-$HOME/.config}/nebula-manager/nebula-manager.conf"
    printf '%s' "${XDG_CONFIG_HOME:-$HOME/.config}/nebula-manager/nebula-manager.conf"
}

# Locate a bundled config template next to the code (no network required).
find_config_template() {
    local c
    for c in \
        "${MANAGER_LIB_DIR:-}/nebula-manager.conf.template" \
        "${MANAGER_ROOT:-}/lib/nebula-manager.conf.template" \
        "${MANAGER_ROOT:-}/nebula-manager.conf" \
        "${NEBULA_MANAGER_TEMPLATE:-}"
    do
        [[ -n "$c" && -f "$c" ]] && { printf '%s' "$c"; return 0; }
    done
    return 1
}

# Quick heuristic: does this look like a nebula-manager.conf (not Nebula's config.yml)?
looks_like_manager_conf() {
    grep -qE '^[[:space:]]*\[(global|server\.)' "$1" 2>/dev/null
}

# Count the enabled [server.*] sections in a manager conf. Read-only; uses
# readable_nebula_config so a privileged config is read via the normal guarded
# path (silent when NEBULA_NO_PROMPT=1, e.g. during menu-state detection).
_conf_count_enabled() {
    local f="$1" src
    [[ -f "$f" ]] || { printf '0'; return 0; }
    src="$(readable_nebula_config "$f" 2>/dev/null)" || { printf '0'; return 0; }
    local n
    n="$(awk '
        { sub(/\r$/, "") }
        /^[[:space:]]*#/ { next }
        { sub(/[[:space:]]*#.*$/, "") }
        /^[[:space:]]*\[server\.[^]]+\][[:space:]]*$/ { if (insec && enabled) c++; insec=1; enabled=0; next }
        /^[[:space:]]*\[/ { if (insec && enabled) c++; insec=0; enabled=0 }
        insec && /^[[:space:]]*enabled[[:space:]]*=[[:space:]]*true[[:space:]]*$/ { enabled=1 }
        END { if (insec && enabled) c++; print c+0 }
    ' "$src")"
    [[ "$src" != "$f" ]] && rm -f "$src"
    printf '%s' "$n"
}

# A human-readable, multi-line summary of what nebula-manager can currently see
# on this host: its own config file, whether Nebula is installed/running as a
# systemd unit, and the active certificate workspace. Used as the Setup/TUI
# prompt so the first screen reflects the *detected* state instead of always
# starting from a download. Never prompts (callers set NEBULA_NO_PROMPT=1).
# Compact, path-focused context shown above the main and Instance Settings
# menus. Plain text (no ANSI) so it renders in both plain and curses menus.
instance_context_summary() {
    local inst="${SERVER_NAME:-default}"
    local svc; svc="$(basename "${NEBULA_SERVICE:-nebula.service}")"
    local ncfg="${NEBULA_DIR:-/etc/nebula}/config.yml"
    local mconf; mconf="${SERVER_CONF:-$(resolve_server_conf)}"
    local cdir; cdir="$(resolve_cert_dir)"
    local cc=""
    printf 'Instance: %s (%s)\n' "$inst" "$svc"
    printf 'Nebula config: %s\n' "$ncfg"
    if [[ -d "$cdir" ]]; then
        cc="$(find "$cdir" -maxdepth 1 -type f -name '*.crt' 2>/dev/null | wc -l | tr -d ' ')"
        printf 'Certificates: %s (%s .crt)\n' "$cdir" "$cc"
    else
        printf 'Certificates: %s (missing)\n' "$cdir"
    fi
    printf 'Manager config: %s' "$mconf"
}

instance_context_refresh() { DYNAMIC_MENU_PROMPT="$(instance_context_summary)"; }

setup_state_summary() {
    local conf; conf="$(resolve_server_conf)"
    local out=""
    if [[ -f "$conf" ]]; then
        if looks_like_manager_conf "$conf"; then
            local n; n="$(_conf_count_enabled "$conf")"
            out+="Manager config: $conf"
            out+=" ($n instance(s) enabled)"
        else
            out+="Manager config: $conf (no instances yet)"
        fi
    else
        out+="Manager config: none yet ($conf)"
    fi
    out+=$'\n'

    if check_nebula_installed 2>/dev/null; then
        out+="Nebula: installed (v${NEBULA_VERSION:-?})"
        local svc; svc="$(basename "${NEBULA_SERVICE:-nebula.service}")"
        if command -v systemctl >/dev/null 2>&1 && systemctl is-enabled "$svc" >/dev/null 2>&1; then
            if systemctl is-active --quiet "$svc"; then out+=" - $svc running"; else out+=" - $svc stopped"; fi
        fi
    else
        out+="Nebula: not installed"
    fi
    out+=$'\n'

    local cdir; cdir="$(resolve_cert_dir)"
    if [[ -d "$cdir" ]]; then
        local cc; cc="$(ls "$cdir"/*.crt 2>/dev/null | wc -l | tr -d ' ')"
        out+="Certificates: $cdir ($cc .crt)"
    else
        out+="Certificates: $cdir (missing)"
    fi
    printf '%s' "$out"
}

# install_config_template <dest> [--force] : copy the bundled template (offline).
install_config_template() {
    local dest="$1" force="${2:-}"
    local tpl; tpl="$(find_config_template)" || { log_error "No bundled config template found (looked in ${MANAGER_LIB_DIR:-lib})"; return 1; }
    if [[ -e "$dest" && "$force" != "--force" ]]; then
        log_error "Config already exists: $dest (use --force to overwrite)"
        return 1
    fi
    ensure_dir "$(dirname "$dest")" || return 1
    if path_requires_root "$dest"; then
        elevate_why "write the Nebula Manager config to $dest" cp "$tpl" "$dest"
    else
        cp "$tpl" "$dest" || { log_error "Failed to write $dest"; return 1; }
    fi
    log_success "Created config from local template: $dest"
}

# refresh_config_template [dest] : download the newest template from the repo.
refresh_config_template() {
    local dest="${1:-$(resolve_server_conf)}"
    if [[ -z "${REPO_BASE:-}" ]]; then log_error "Unknown source repo for template refresh."; return 1; fi
    local url="${REPO_BASE}/nebula-manager.conf" tmp
    tmp="$(mktemp)"
    if ! curl -fsSL "$url" -o "$tmp" || [[ ! -s "$tmp" ]]; then
        rm -f "$tmp"; log_error "Could not download template from $url"; return 1
    fi
    ensure_dir "$(dirname "$dest")" || { rm -f "$tmp"; return 1; }
    if path_requires_root "$dest"; then
        elevate_why "update the config template at $dest" cp "$tmp" "$dest"
    else
        cp "$tmp" "$dest" || { rm -f "$tmp"; log_error "Failed to write $dest"; return 1; }
    fi
    rm -f "$tmp"
    log_success "Refreshed config from $url"
}

# config_use_file <path> : adopt an existing file as the active nebula-manager.conf
# after validating it really is a manager conf (not Nebula's config.yml).
# Sets CONF_OVERRIDE/SERVER_CONF on success. Returns 1 on invalid input.
config_use_file() {
    local path="$1"
    if [[ -z "$path" || ! -f "$path" ]]; then
        log_error "Not a file: ${path:-<empty>}"
        return 1
    fi
    if ! looks_like_manager_conf "$path"; then
        log_error "$path does not look like a nebula-manager.conf"
        log_info "Expected [global] and/or [server.NAME] sections (Nebula's own config.yml is different)."
        return 1
    fi
    CONF_OVERRIDE="$path"
    SERVER_CONF="$path"
    log_success "Using config: $CONF_OVERRIDE"
    return 0
}

# config remove [--force]
config_remove_cli() {
    local force=0
    while (($#)); do
        case "$1" in
            --force|-f) force=1 ;;
            --config)   shift; CONF_OVERRIDE="${1:-}" ;;
        esac
        shift
    done
    SERVER_CONF="$(resolve_server_conf)"
    if [[ ! -f "$SERVER_CONF" ]]; then log_warn "No config to remove: $SERVER_CONF"; return 0; fi
    if (( force == 0 )); then
        if [[ ! -t 0 ]]; then log_error "Refusing to delete without --force (non-interactive)."; return 1; fi
        local a; read -rp "$(show_status 'question') Delete $SERVER_CONF? [y/N]: " a
        [[ "$a" =~ ^[Yy] ]] || { log_info "Aborted."; return 1; }
    fi
    if path_requires_root "$SERVER_CONF"; then
        elevate_why "delete $SERVER_CONF" rm -f "$SERVER_CONF"
    else
        rm -f "$SERVER_CONF"
    fi
    log_success "Removed $SERVER_CONF"
}

# Headless: nebula-manager config [path|init|refresh]
config_cli() {
    local sub="${1:-path}"; shift || true
    case "$sub" in
        path|show) printf '%s\n' "$SERVER_CONF" ;;
        init|create)
            local force="" dest=""
            while (($#)); do
                case "$1" in
                    --force|-f) force="--force" ;;
                    --config) shift; CONF_OVERRIDE="$1" ;;
                    *) dest="$1" ;;
                esac
                shift
            done
            [[ -n "$dest" ]] && CONF_OVERRIDE="$dest"
            SERVER_CONF="$(resolve_server_conf)"
            install_config_template "$SERVER_CONF" "$force"
            ;;
        refresh|update) refresh_config_template "$SERVER_CONF" ;;
        edit) "${EDITOR:-${VISUAL:-vi}}" "$SERVER_CONF" ;;
        rm|remove|delete) config_remove_cli "$@" ;;
        *) log_error "Unknown 'config' subcommand: $sub (path|init|refresh|edit|remove)"; return 2 ;;
    esac
}

###################################################################
#################### [server.*] management ########################
###################################################################

# Write a prepared file into place (elevating only if the target needs it).
_conf_write() {
    local src="$1"
    if path_requires_root "$SERVER_CONF"; then
        elevate_why "update $SERVER_CONF" cp "$src" "$SERVER_CONF"
    else
        cp "$src" "$SERVER_CONF"
    fi
}

_conf_ensure_exists() {
    [[ -f "$SERVER_CONF" ]] && return 0
    ensure_dir "$(dirname "$SERVER_CONF")" || return 1
    local tmp; tmp="$(mktemp)"
    {
        printf '# nebula-manager.conf (created by "nebula-manager server")\n'
        printf '[global]\n'
        printf 'bin_path=%s\n' "${NEBULA_BIN_PATH:-/usr/local/bin}"
        printf 'cert_dir=%s\n' "$(resolve_cert_dir)"
    } > "$tmp"
    _conf_write "$tmp"; rm -f "$tmp"
}

server_section_exists() {
    [[ -f "$SERVER_CONF" ]] && grep -qF "[server.$1]" "$SERVER_CONF"
}

# server_add_entry <name> [dir] [service] [enabled] [role] [host]
# Adds or replaces the [server.<name>] section in $SERVER_CONF.
server_add_entry() {
    local name="$1" dir="${2:-}" service="${3:-}" enabled="${4:-true}" role="${5:-}" host="${6:-}"
    [[ -n "$name" ]] || { log_error "instance name is required"; return 2; }
    _conf_ensure_exists || return 1

    local tmp; tmp="$(mktemp)"
    {
        # keep everything except an existing [server.<name>] section (re-add below)
        awk -v sec="server.$name" '
            /^\[/ { skip = ($0 == "[" sec "]") }
            skip { next }
            { print }
        ' "$SERVER_CONF" 2>/dev/null || true
        printf '\n[server.%s]\n' "$name"
        [[ -n "$dir"     ]] && printf 'dir=%s\n'     "$dir"
        [[ -n "$service" ]] && printf 'service=%s\n' "$service"
        [[ -n "$role"    ]] && printf 'role=%s\n'    "$role"
        [[ -n "$host"    ]] && printf 'host=%s\n'    "$host"
        printf 'enabled=%s\n' "$enabled"
    } > "$tmp"
    if _conf_write "$tmp"; then
        log_success "Added server '${name}' to $SERVER_CONF"
    else
        rm -f "$tmp"; return 1
    fi
    rm -f "$tmp"
}

# server_remove_entry <name>
server_remove_entry() {
    local name="$1"
    server_section_exists "$name" || { log_error "No [server.$name] in $SERVER_CONF"; return 1; }
    local tmp; tmp="$(mktemp)"
    awk -v sec="server.$name" '
        /^\[/ { skip = ($0 == "[" sec "]") }
        skip { next }
        { print }
    ' "$SERVER_CONF" > "$tmp"
    _conf_write "$tmp" && log_success "Removed instance '${name}'" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
}

# server_set_enabled <name> <true|false>
server_set_enabled() {
    local name="$1" val="$2"
    server_section_exists "$name" || { log_error "No [server.$name] in $SERVER_CONF"; return 1; }
    local tmp; tmp="$(mktemp)"
    awk -v sec="server.$name" -v val="$val" '
        $0 == "[" sec "]" { insec=1; print; next }
        /^\[/ { if (insec && !set) print "enabled=" val; insec=0 }
        insec && /^[[:space:]]*enabled[[:space:]]*=/ { print "enabled=" val; set=1; next }
        { print }
        END { if (insec && !set) print "enabled=" val }
    ' "$SERVER_CONF" > "$tmp"
    _conf_write "$tmp" && log_success "Set [server.${name}] enabled=${val}" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
}

# Print "name|dir|service|enabled|role|host" for each [server.*] (raw config).
server_entries() {
    local conf_src
    conf_src="$(readable_nebula_config "$SERVER_CONF")" || return 1
    awk '
        /^\[server\./ {
            if (n) print n"|"d"|"sv"|"en"|"ro"|"ho
            n=$0; sub(/^\[server\./,"",n); sub(/\][[:space:]]*$/,"",n)
            d=""; sv=""; en=""; ro=""; ho=""; next
        }
        /^\[/ { if (n) print n"|"d"|"sv"|"en"|"ro"|"ho; n="" }
        /^[[:space:]]*dir[[:space:]]*=/     { v=$0; sub(/^[^=]*=[[:space:]]*/,"",v); d=v }
        /^[[:space:]]*service[[:space:]]*=/ { v=$0; sub(/^[^=]*=[[:space:]]*/,"",v); sv=v }
        /^[[:space:]]*enabled[[:space:]]*=/ { v=$0; sub(/^[^=]*=[[:space:]]*/,"",v); en=v }
        /^[[:space:]]*role[[:space:]]*=/    { v=$0; sub(/^[^=]*=[[:space:]]*/,"",v); ro=v }
        /^[[:space:]]*host[[:space:]]*=/    { v=$0; sub(/^[^=]*=[[:space:]]*/,"",v); ho=v }
        END { if (n) print n"|"d"|"sv"|"en"|"ro"|"ho }
    ' "$conf_src"
    [[ "$conf_src" != "$SERVER_CONF" ]] && rm -f "$conf_src"
    return 0
}

server_list() {
    [[ -f "$SERVER_CONF" ]] || { log_error "No config: $SERVER_CONF"; return 1; }
    local rows; rows="$(server_entries)" || { log_error "Cannot read $SERVER_CONF"; return 1; }
    [[ -n "$rows" ]] || { log_warn "No instances ([server.*]) in $SERVER_CONF"; return 0; }
    printf '%-20s %-8s %-24s %-24s %s\n' "Name" "Enabled" "Dir" "Service" "Role/Host"
    local n d sv en ro ho
    while IFS='|' read -r n d sv en ro ho; do
        [[ -z "$n" ]] && continue
        printf '%-20s %-8s %-24s %-24s %s\n' "$n" "${en:-?}" "$d" "$sv" "${ro}${ro:+ }${ho}"
    done <<< "$rows"
}

server_add_cli() {
    local name="" dir="" service="" enabled="true" role="" host=""
    while (($#)); do
        case "$1" in
            --dir|-d)     shift; dir="${1:-}" ;;
            --service|-s) shift; service="${1:-}" ;;
            --role)       shift; role="${1:-}" ;;
            --host)       shift; host="${1:-}" ;;
            --enabled)    shift; enabled="${1:-true}" ;;
            --disabled)   enabled="false" ;;
            --config)     shift; CONF_OVERRIDE="${1:-}" ;;
            *)            [[ -z "$name" ]] && name="$1" || log_warn "Ignoring extra argument: $1" ;;
        esac
        shift
    done
    if [[ -z "$name" ]]; then
        echo "Usage: nebula-manager server add NAME [--dir DIR] [--service UNIT] [--role R] [--host H:P] [--disabled]" >&2
        return 2
    fi
    SERVER_CONF="$(resolve_server_conf)"
    [[ -z "$dir" ]]     && { dir="/etc/nebula";            log_warn "Using default dir=$dir (override with --dir)"; }
    [[ -z "$service" ]] && { service="nebula.service";      log_warn "Using default service=$service (override with --service)"; }
    server_add_entry "$name" "$dir" "$service" "$enabled" "$role" "$host"
}

server_remove_cli() {
    local name="${1:-}" sub
    [[ -n "$name" ]] || { echo "Usage: nebula-manager server remove NAME" >&2; return 2; }
    shift || true
    while (($#)); do case "$1" in --config) shift; CONF_OVERRIDE="${1:-}";; esac; shift; done
    SERVER_CONF="$(resolve_server_conf)"
    server_remove_entry "$name"
}

server_toggle_cli() {
    local want="$1"; shift || true
    local name="${1:-}"
    [[ -n "$name" ]] || { echo "Usage: nebula-manager server $want NAME" >&2; return 2; }
    shift || true
    while (($#)); do case "$1" in --config) shift; CONF_OVERRIDE="${1:-}";; esac; shift; done
    SERVER_CONF="$(resolve_server_conf)"
    [[ "$want" == enable ]] && server_set_enabled "$name" true || server_set_enabled "$name" false
}

server_cli() {
    local sub="${1:-list}"; shift || true
    case "$sub" in
        add)            server_add_cli "$@" ;;
        list|ls)        SERVER_CONF="$(resolve_server_conf)"; server_list ;;
        remove|rm|del)  server_remove_cli "$@" ;;
        enable)         server_toggle_cli enable "$@" ;;
        disable)        server_toggle_cli disable "$@" ;;
        *) log_error "Unknown instance subcommand: $sub (add|list|remove|enable|disable)"; return 2 ;;
    esac
}

# Function to load global variables from conf file
load_global_config() {
    if [[ ! -f "$SERVER_CONF" ]]; then
        return
    fi
    # A system config may be owned by root/service user; read it read-only via a
    # passwordless elevated copy when possible, otherwise fall back to defaults.
    local conf_src="$SERVER_CONF" conf_tmp=""
    if [[ ! -r "$SERVER_CONF" ]]; then
        conf_tmp="$(readable_nebula_config "$SERVER_CONF" 2>/dev/null)" || conf_tmp=""
        if [[ -n "$conf_tmp" && "$conf_tmp" != "$SERVER_CONF" ]]; then
            conf_src="$conf_tmp"
        else
            log_warn "Cannot read $SERVER_CONF (permission denied); using defaults."
            return
        fi
    fi
    eval "$(
        awk -F= '
            { sub(/\r$/, "") }
            /^[ \t]*#/ { next }
            { sub(/[ \t]*#.*$/, "") }
            /^[ \t]*$/ { next }
            /^\[global\]/ { in_global = 1; next }
            /^\[.*\]/ { in_global = 0; next }
            in_global && NF == 2 {
                gsub(/^[ \t]+|[ \t]+$/, "", $1)
                gsub(/^[ \t]+|[ \t]+$/, "", $2)
                key = "GLOBAL_" toupper($1)
                gsub("-", "_", key)
                printf "export %s=\"%s\"\n", key, $2
            }
        ' "$conf_src"
    )"
    [[ -n "$conf_tmp" && "$conf_tmp" != "$SERVER_CONF" ]] && rm -f "$conf_tmp"
    : "${NEBULA_CERT_FOLDER:=${GLOBAL_CERT_FOLDER:-certs}}"
    : "${NEBULA_BIN_PATH:=${GLOBAL_BIN_PATH:-/usr/local/bin}}"
    : "${USE_COLOR:=${GLOBAL_USE_COLOR:-true}}"
    : "${USE_ICONS:=${GLOBAL_USE_ICONS:-true}}"
    : "${DISABLE_VERSION_CHECK:=${GLOBAL_DISABLE_VERSION_CHECK:-false}}"
    : "${IGNORE_DEPENDENCY_CHECK:=${GLOBAL_IGNORE_DEPENDENCY_CHECK:-false}}"
    : "${IGNORE_NEBULA_UPDATE:=${GLOBAL_IGNORE_NEBULA_UPDATE:-false}}"
    # Default Nebula listen port, used by diagnostics when config.yml has
    # `listen.port: 0` (OS-assigned) and auto-detection is unavailable.
    : "${NEBULA_DEFAULT_PORT:=${GLOBAL_DEFAULT_PORT:-4242}}"
    export NEBULA_DEFAULT_PORT
    # Explicit cert workspace in the conf (new key) wins over the legacy cert_folder
    : "${NEBULA_KEYS_DIR:=${GLOBAL_CERT_DIR:-}}"
    export NEBULA_KEYS_DIR
    if [[ "$USE_COLOR" == "false" ]]; then
        local var
        for var in "${NEBULA_COLOR_VARS[@]}"; do
            declare -g "$var="
        done
    fi
}

# Function to load server variables from conf file
load_server_config() {
    local server="$1" conf_src
    conf_src="$(readable_nebula_config "$SERVER_CONF")" || return 1
    eval "$(
        awk -F= -v s="server.$server" '
            { sub(/\r$/, "") }
            /^[ \t]*#/ { next }
            { sub(/[ \t]*#.*$/, "") }
            /^[ \t]*$/ { next }
            /^\[server\.[^]]+\]/ {
                in_server = 0
                section = substr($0, 2, length($0) - 2)
                if (section == s) in_server = 1
                next
            }
            in_server && NF == 2 {
                gsub(/^[ \t]+|[ \t]+$/, "", $1)
                gsub(/^[ \t]+|[ \t]+$/, "", $2)
                key = "NEBULA_" toupper($1)
                gsub("-", "_", key)
                printf "export %s=\"%s\"\n", key, $2
            }
        ' "$conf_src"
    )"
    [[ "$conf_src" != "$SERVER_CONF" ]] && rm -f "$conf_src"
}

# Offer to open a config file in the user's editor (interactive only).
_offer_edit_config() {
    [[ -t 0 && -t 1 ]] || return 0
    local e
    read -rp "$(show_status 'question') Open ${SERVER_CONF} in an editor now? [Y/n]: " e
    [[ "$e" =~ ^[Nn] ]] && return 0
    "${EDITOR:-${VISUAL:-vi}}" "$SERVER_CONF"
}

# Function for server selection
select_nebula_server() {
    if [[ ! -f "$SERVER_CONF" ]]; then
        return 1
    fi

    # The config may be owned by the service user/root; get a readable copy
    # (prompting for sudo if needed) before parsing it.
    local conf_src conf_tmp=""
    if ! conf_src="$(readable_nebula_config "$SERVER_CONF")"; then
        log_error "Cannot read ${CYAN}$SERVER_CONF${RED} (permission denied)."
        log_info "Approve the temporary sudo read when prompted, or choose a readable nebula-manager.conf."
        return 1
    fi
    [[ "$conf_src" != "$SERVER_CONF" ]] && conf_tmp="$conf_src"

    local -a servers
    mapfile -t servers < <(
    awk '
        { sub(/\r$/, "") }
        /^[[:space:]]*#/ { next }
        { sub(/[[:space:]]*#.*$/, "") }
        /^[[:space:]]*$/ { next }
        /^\[server\.[^]]+\][[:space:]]*$/ {
            line = $0
            sub(/^\[server\./, "", line)
            sub(/\][[:space:]]*$/, "", line)
            server = line
            dir = ""
            next
        }
        /^[[:space:]]*dir[[:space:]]*=/ {
            dir_line = $0
            sub(/^[[:space:]]*dir[[:space:]]*=/, "", dir_line)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", dir_line)
            dir = dir_line
            next
        }
        /^[[:space:]]*enabled[[:space:]]*=[[:space:]]*true[[:space:]]*$/ {
            print server "\t" dir
        }
    ' "$conf_src"
    )
    [[ -n "$conf_tmp" ]] && rm -f "$conf_tmp"

    if (( ${#servers[@]} == 0 )); then
        log_error "No enabled instances ([server.*]) in ${CYAN}$SERVER_CONF"
        log_info "This must be a nebula-manager.conf (with [global] and [server.NAME]) - not Nebula's config.yml."
        return 1
    fi

    local s sname
    for s in "${servers[@]}"; do
        sname="${s%%$'\t'*}"
        [[ "$sname" == nebula-example* ]] && {
            log_error "Placeholder instance [$sname] found in ${CYAN}$SERVER_CONF${RED} - please replace it with your own instances."
            return 1
        }
    done

    if (( ${#servers[@]} == 1 )); then
        local server_name server_dir
        IFS=$'\t' read -r server_name server_dir <<< "${servers[0]}"
        SELECTED_SERVER="$server_name"
    else
        echo -e "${BOLD}${CYAN}Available Nebula Instances:${RESET}"
        local name_width=$(( $(printf "%s\n" "${servers[@]}" | awk -F'\t' '{print length($1)}' | sort -nr | head -n1) + 6 ))
        local i
        for i in "${!servers[@]}"; do
            local name dir cfg iface status ip_net
            IFS=$'\t' read -r name dir <<< "${servers[i]}"
            cfg="$dir/config.yml"
            iface=""
            ip_net="[${GRAY}N/A${RESET}]"
            [[ -r "$cfg" ]] && iface=$(iface_from_config "$cfg")
            if [[ -n "$iface" ]] && iface_is_up "$iface"; then
                local ip_addr; ip_addr=$(ip addr show "$iface" | grep 'inet ' | awk '{print $2}')
                status="[${GREEN}Active${RESET}]"
                ip_net="[${YELLOW}$ip_addr${RESET}]      "
            else
                status="[${GRAY}Inactive${RESET}]"
            fi
            local color_code; color_code=$(hash_color_256 "$name")
            printf " ${BOLD}${YELLOW}%d.${RESET} \e[38;5;%sm%-*s\e[0m %-*b %b\n" \
                "$((i+1))" "$color_code" "$name_width" "$name" \
                20 "$status" "$ip_net"
        done
        while true; do
            read -p "$(show_status 'question') Choose an instance [1-${#servers[@]}]: " choice
            if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#servers[@]} )); then
                local server_name server_dir
                IFS=$'\t' read -r server_name server_dir <<< "${servers[$((choice-1))]}"
                SELECTED_SERVER="$server_name"
                break
            else
                log_error "Invalid selection."
            fi
        done
    fi

    SERVER_NAME="$SELECTED_SERVER"
    load_server_config "$SERVER_NAME"
    ui_clear
}

###################################################################
################ Self-update / remote resolution ##################
###################################################################
# The update check follows the repo this copy came from, so a fork checks
# itself instead of upstream:
#   $NEBULA_MANAGER_REPO (owner/repo)  ->  git 'origin'  ->  built-in default.
# An update is only offered when the published version is strictly NEWER.

_normalize_repo_slug() {
    local url="$1"
    url="${url%.git}"
    url="${url#git@github.com:}"
    url="${url#ssh://git@github.com/}"
    url="${url#https://github.com/}"
    url="${url#http://github.com/}"
    url="${url#github.com/}"
    printf '%s' "$url"
}

manager_remote_repo() {
    if [[ -n "${NEBULA_MANAGER_REPO:-}" ]]; then printf '%s' "$NEBULA_MANAGER_REPO"; return 0; fi
    local url=""
    if [[ -n "${MANAGER_ROOT:-}" && -d "${MANAGER_ROOT}/.git" ]] && command -v git >/dev/null 2>&1; then
        url="$(git -C "$MANAGER_ROOT" remote get-url origin 2>/dev/null)"
    fi
    if [[ -n "$url" ]]; then
        local slug; slug="$(_normalize_repo_slug "$url")"
        case "$slug" in */*) printf '%s' "$slug"; return 0 ;; esac
    fi
    printf '%s' "${NEBULA_MANAGER_DEFAULT_REPO:-iotempire/nebula-manager}"
}

manager_remote_ref() { printf '%s' "${NEBULA_MANAGER_REF:-main}"; }

# Populate the *_URL globals (and the version cache) from the resolved repo/ref.
init_remote_urls() {
    local repo ref base safe
    repo="$(manager_remote_repo)"
    ref="$(manager_remote_ref)"
    base="https://raw.githubusercontent.com/${repo}/refs/heads/${ref}"
    safe="$(printf '%s' "$repo" | tr '/' '_')"
    REPO_SLUG="$repo"
    REPO_REF="$ref"
    REPO_BASE="$base"
    SERVER_CONF_URL="${base}/nebula-manager.conf"
    VERSION_URL="${base}/latest_version.txt"
    RELEASE_PAGE="https://github.com/${repo}"
    if [[ "${NEBULA_MANAGER_SINGLE_FILE:-0}" == "1" ]]; then
        # The single-file build is published as a release asset, not in the tree.
        SCRIPT_URL="${NEBULA_MANAGER_SINGLE_URL:-${RELEASE_PAGE}/releases/latest/download/nebula-manager}"
    else
        SCRIPT_URL="${base}/nebula-manager"
    fi
    # Key the cache by repo so a fork never reuses upstream's cached version.
    VERSION_CACHE_FILE="/tmp/nebula-manager-version-${safe}.cache"
    export REPO_SLUG REPO_REF REPO_BASE SERVER_CONF_URL SCRIPT_URL VERSION_URL RELEASE_PAGE VERSION_CACHE_FILE
}

# version_gt <a> <b> -> success when a > b (version-sort aware: 1.10 > 1.9)
version_gt() {
    [[ "$1" == "$2" ]] && return 1
    [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]
}

# update_available <local> <remote> -> success only when remote is strictly newer
update_available() { version_gt "$2" "$1"; }

# NOTE: not called in this fork. `check_script_update` is the only caller and
# its startup call in `tui_main` is commented out, because this tree is a
# rewrite of upstream's monolith and a self-update would replace it.
# Install an update. Git checkouts are never auto-clobbered (you may have local
# work); file installs fetch the entrypoint + modules with checksum checking.
perform_manager_update() {
    local latest="$1"
    if [[ "${NEBULA_MANAGER_SINGLE_FILE:-0}" != "1" ]] \
        && [[ -n "${MANAGER_ROOT:-}" && -d "${MANAGER_ROOT}/.git" ]] \
        && command -v git >/dev/null 2>&1; then
        log_warn "This is a git checkout; update it from your remote to preserve local changes:"
        echo -e "    ${CYAN}git -C \"$MANAGER_ROOT\" pull --ff-only${RESET}"
        return 1
    fi

    local tmp; tmp="$(mktemp -d)"
    local entry="$tmp/nebula-manager" sum="$tmp/nebula-manager.sha256"
    curl -fsSL "$SCRIPT_URL" -o "$entry" || { log_error "Download failed."; rm -rf "$tmp"; return 1; }
    curl -fsSL "${SCRIPT_URL}.sha256" -o "$sum" || { log_error "Failed to fetch checksum."; rm -rf "$tmp"; return 1; }
    local expected actual
    expected="$(awk '$2=="nebula-manager"{print $1}' "$sum")"
    actual="$(sha256sum "$entry" | awk '{print $1}')"
    if [[ -z "$expected" || "$expected" != "$actual" ]]; then
        log_error "Checksum mismatch. Update aborted."
        log_info "Expected: ${expected:-<none>}"
        log_info "Actual:   $actual"
        rm -rf "$tmp"
        return 1
    fi

    if [[ "${NEBULA_MANAGER_SINGLE_FILE:-0}" == "1" ]]; then
        # The single file already contains the modules and assets.
        local single_target="${SCRIPT_PATH:-$0}"
        if path_requires_root "$single_target"; then
            if ! elevate cp "$entry" "$single_target" || ! elevate chmod +x "$single_target"; then
                log_error "Failed to install the update."
                rm -rf "$tmp"
                return 1
            fi
        else
            if ! cp "$entry" "$single_target" || ! chmod +x "$single_target"; then
                log_error "Failed to install the update."
                rm -rf "$tmp"
                return 1
            fi
        fi
        rm -rf "$tmp"
        log_success "Updated to version v$latest. Please rerun."
        return 0
    fi

    mkdir -p "$tmp/lib/bundle"
    curl -fsSL "${REPO_BASE}/VERSION" -o "$tmp/VERSION" \
        || { log_error "Failed to download VERSION."; rm -rf "$tmp"; return 1; }
    local m
    for m in ui.sh pki.sh bench.sh system.sh import.sh policy.sh select.sh store.sh fleet.sh nebula-manager.conf.template; do
        curl -fsSL "${REPO_BASE}/lib/${m}" -o "$tmp/lib/${m}" \
            || { log_error "Failed to download lib/${m}"; rm -rf "$tmp"; return 1; }
    done
    for m in install.sh install.ps1 README.txt; do
        curl -fsSL "${REPO_BASE}/lib/bundle/${m}" -o "$tmp/lib/bundle/${m}" \
            || { log_error "Failed to download lib/bundle/${m}"; rm -rf "$tmp"; return 1; }
    done

    local target="${SCRIPT_PATH:-$0}" libdir="${MANAGER_LIB_DIR:-}"
    local verdir; verdir="$(dirname "$libdir")"
    if path_requires_root "$target"; then
        elevate cp "$entry" "$target" && elevate chmod +x "$target"
        [[ -n "$libdir" ]] && elevate cp -a "$tmp/lib/." "$libdir/"
        [[ -n "$libdir" ]] && elevate cp "$tmp/VERSION" "$verdir/VERSION"
    else
        cp "$entry" "$target" && chmod +x "$target"
        [[ -n "$libdir" ]] && cp -a "$tmp/lib/." "$libdir/"
        [[ -n "$libdir" ]] && cp "$tmp/VERSION" "$verdir/VERSION"
    fi
    rm -rf "$tmp"
    log_success "Updated to version v$latest. Please rerun."
    return 0
}

# NOTE: intentionally not invoked by the TUI in this fork (see `tui_main` in
# `nebula-manager`). Kept so repo/version resolution stays available to
# `paths`, the tests and a deliberate re-enable.
check_script_update() {
  [[ "${DISABLE_VERSION_CHECK:-false}" == true ]] && return
  local now last_check_age latest_version
  now=$(date +%s)
  if [[ -f "$VERSION_CACHE_FILE" ]]; then
    local last_check
    last_check=$(stat -c %Y "$VERSION_CACHE_FILE")
    last_check_age=$(( now - last_check ))
    if (( last_check_age < VERSION_CACHE_TTL_SECONDS )); then
      latest_version=$(cat "$VERSION_CACHE_FILE")
    fi
  fi
  if [[ -z "$latest_version" ]]; then
    latest_version=$(curl -fsSL "$VERSION_URL" 2>/dev/null) || {
      log_info "Could not fetch version info from ${REPO_SLUG:-$VERSION_URL}."
      return
    }
    latest_version="$(printf '%s' "$latest_version" | tr -d '[:space:]')"
    if [[ ! "$latest_version" =~ ^[0-9] ]]; then
      log_info "Unexpected version data from $VERSION_URL."
      return
    fi
    echo "$latest_version" > "$VERSION_CACHE_FILE"
  fi

  if [[ "$latest_version" == "$MANAGER_VERSION" ]]; then
    return
  fi
  if update_available "$MANAGER_VERSION" "$latest_version"; then
    echo -e "$(show_status 'warning') $(get_icon 'package')${YELLOW}Update available for ${BOLD}${ORANGE}Nebula Manager${RESET}${YELLOW}: v$latest_version (you have ${RED}v$MANAGER_VERSION${YELLOW})${RESET}"
    echo -e "$(show_status 'info') $(get_icon 'link')${BLUE}Release notes: $RELEASE_PAGE/releases${RESET}"
    read -rp "$(show_status 'question') Do you want to update to the latest version? [y/N]: " answer
    case "$answer" in
      [Yy]*) perform_manager_update "$latest_version" && exit 0 ;;
      *) log_info "Continuing with current version v$MANAGER_VERSION" ;;
    esac
  else
    # Local build is newer than the published one (fork ahead / stale upstream).
    log_info "Local v$MANAGER_VERSION is newer than ${REPO_SLUG:-remote} v$latest_version; no update needed."
  fi
}

###################################################################
######################## Config / firewall editing #################
###################################################################

# Editing a possibly service-owned config: never run yq against a path the
# current user cannot read/write. Work on a user-owned copy and write it back
# only once (with a backup) when the editor finishes.
CONFIG_EDIT_SOURCE=""
CONFIG_EDIT_WORK=""
CONFIG_EDIT_TMP=""
CONFIG_EDIT_HASH=""

config_edit_begin() {
    local src="${1:-}" r
    CONFIG_EDIT_SOURCE="$src"; CONFIG_EDIT_WORK=""; CONFIG_EDIT_TMP=""; CONFIG_EDIT_HASH=""
    [[ -f "$src" ]] || { log_error "Config file not found: $src"; return 1; }

    # Editable in place: no elevation and no copy needed.
    if [[ -r "$src" && -w "$src" ]]; then
        CONFIG_EDIT_WORK="$src"
        return 0
    fi

    # Readable, or readable through the normal one-time sudo path.
    r="$(readable_nebula_config "$src")" || r=""
    if [[ -z "$r" ]]; then
        log_error "Cannot read Nebula config at $src (permission denied)."
        log_info "Approve the temporary sudo read when prompted, or point NEBULA_LOCAL_CONFIG at a readable copy."
        return 1
    fi
    if [[ "$r" == "$src" ]]; then
        CONFIG_EDIT_WORK="$(mktemp)" || return 1
        cp "$r" "$CONFIG_EDIT_WORK" || { rm -f "$CONFIG_EDIT_WORK"; CONFIG_EDIT_WORK=""; return 1; }
    else
        CONFIG_EDIT_WORK="$r"      # readable_nebula_config already made a copy
    fi
    CONFIG_EDIT_TMP="$CONFIG_EDIT_WORK"
    CONFIG_EDIT_HASH="$(sha256sum "$CONFIG_EDIT_WORK" 2>/dev/null | awk '{print $1}')"
    log_info "Editing a working copy; changes are written back to $src when you finish."
    debug_info "edit: working copy $CONFIG_EDIT_WORK (source $src)"
    return 0
}

# Write the working copy back (if needed), keeping a timestamped backup.
config_edit_commit() {
    local src="${CONFIG_EDIT_SOURCE:-}" work="${CONFIG_EDIT_WORK:-}" bak now
    [[ -n "$src" && -n "$work" ]] || return 0

    if [[ "$work" == "$src" ]]; then
        log_success "Updated $src"
        CONFIG_EDIT_SOURCE=""; CONFIG_EDIT_WORK=""; CONFIG_EDIT_TMP=""; CONFIG_EDIT_HASH=""
        return 0
    fi

    now="$(sha256sum "$work" 2>/dev/null | awk '{print $1}')"
    if [[ -n "$CONFIG_EDIT_HASH" && "$now" == "$CONFIG_EDIT_HASH" ]]; then
        rm -f "$work"
        log_info "No changes to save."
        CONFIG_EDIT_SOURCE=""; CONFIG_EDIT_WORK=""; CONFIG_EDIT_TMP=""; CONFIG_EDIT_HASH=""
        return 0
    fi

    bak="${src}.bak.$(date +%Y%m%d-%H%M%S)"
    if ! elevate_why "back up the Nebula config before saving changes" cp -p "$src" "$bak"; then
        log_error "Could not back up $src; the config was not changed."
        log_info "Your edits are preserved at $work."
        return 1
    fi
    if ! elevate_why "write the edited Nebula config to $src" cp "$work" "$src"; then
        log_error "Could not write $src; the original is unchanged."
        log_info "Your edits are preserved at $work."
        return 1
    fi
    _nebula_info_derive "$work" "$src" >/dev/null 2>&1 || true
    rm -f "$work"
    log_success "Updated $src (backup: $bak)"
    CONFIG_EDIT_SOURCE=""; CONFIG_EDIT_WORK=""; CONFIG_EDIT_TMP=""; CONFIG_EDIT_HASH=""
    return 0
}

config_edit_cancel() {
    if [[ -n "${CONFIG_EDIT_WORK:-}" && "${CONFIG_EDIT_WORK}" != "${CONFIG_EDIT_SOURCE:-}" ]]; then
        rm -f "$CONFIG_EDIT_WORK"
    fi
    CONFIG_EDIT_SOURCE=""; CONFIG_EDIT_WORK=""; CONFIG_EDIT_TMP=""; CONFIG_EDIT_HASH=""
}

###################################################################
################ Firewall groups / templates ######################
###################################################################

# firewall_known_groups [cert_dir]
# Print "group<TAB>cert-count", most-used first. Quietly returns nothing when
# there is no certificate workspace (e.g. a fresh host).
firewall_known_groups() {
    if declare -F cert_group_counts >/dev/null; then
        cert_group_counts "${1:-$(resolve_cert_dir)}"
        return 0
    fi
    return 0
}

# firewall_pick_groups <current-csv>
# Checkbox picker over the groups discovered in the certificate workspace (plus
# any group already on the rule). Returns the chosen comma-separated list, or
# non-zero on cancel. "Type a group name manually" adds groups with no certs.
firewall_pick_groups() {
    local current="${1:-}"
    local -a known=() counts=() names=() triples=()
    local g c i status found k
    while IFS=$'\t' read -r g c; do
        [[ -z "$g" ]] && continue
        known+=("$g"); counts+=("$c")
    done < <(firewall_known_groups)

    # Keep groups that are already on the rule even if no cert carries them.
    local IFS=','
    for g in $current; do
        g="${g#"${g%%[![:space:]]*}"}"
        g="${g%"${g##*[![:space:]]}"}"
        [[ -z "$g" ]] && continue
        found=0
        for k in "${known[@]}"; do [[ "$k" == "$g" ]] && { found=1; break; }; done
        (( found )) || { known+=("$g"); counts+=("?"); }
    done

    for i in "${!known[@]}"; do
        _pki_groups_have "$current" "${known[i]}" && status=on || status=off
        names+=("${known[i]}")
        triples+=( "g$i" "${known[i]} (${counts[i]} cert(s))" "$status" )
    done
    # With no known groups, preselect the manual entry so Enter leads somewhere.
    if (( ${#known[@]} == 0 )); then
        triples+=( "__manual__" "Type a group name manually…" "on" )
    else
        triples+=( "__manual__" "Type a group name manually…" "off" )
    fi

    local chosen tag hint
    hint="$(ui_checklist_hint)"
    chosen="$(ui_checklist "Peer groups" \
        "Groups this rule applies to (none = no group constraint).
$hint" "${triples[@]}")" || return 1

    local -a picked=() selected=()
    while IFS= read -r tag; do
        [[ -n "$tag" ]] && selected+=("$tag")
    done <<< "$chosen"
    # Iterate the array (not stdin): the manual branch below prompts for input.
    for tag in "${selected[@]}"; do
        if [[ "$tag" == "__manual__" ]]; then
            local extra
            extra="$(ui_input "Peer groups" "Group name(s), comma-separated:")" || continue
            [[ -n "$extra" ]] && picked+=("$extra")
            continue
        fi
        i="${tag#g}"
        [[ "$i" =~ ^[0-9]+$ ]] || continue
        picked+=("${names[i]}")
    done

    # Join, split manual comma lists, validate, dedupe (order preserved).
    local joined="" acc="" p
    for p in "${picked[@]}"; do joined="${joined:+$joined,}$p"; done
    local IFS=','
    for p in $joined; do
        p="${p#"${p%%[![:space:]]*}"}"
        p="${p%"${p##*[![:space:]]}"}"
        [[ -z "$p" ]] && continue
        _pki_group_name_valid "$p" || { log_warn "Ignoring invalid group name: $p"; continue; }
        _pki_groups_have "$acc" "$p" || acc="${acc:+$acc,}$p"
    done
    printf '%s' "$acc"
}

_firewall_port_valid() { [[ "$1" =~ ^(any|fragment|[0-9]+(-[0-9]+)?)$ ]]; }
_firewall_proto_valid() { [[ "$1" =~ ^(any|tcp|udp|icmp)$ ]]; }

# firewall_add_rule <config> <inbound|outbound> <port> <proto> <groups> [host] [cidr]
firewall_add_rule() {
    local config_file="$1" direction="$2" port="$3" proto="$4" groups="$5"
    local host="${6:-}" cidr="${7:-}" prefix idx g
    if [[ "$direction" != inbound && "$direction" != outbound ]]; then
        log_error "Invalid firewall direction: $direction"; return 2
    fi
    _firewall_port_valid "$port"  || { log_error "Invalid port: $port"; return 2; }
    _firewall_proto_valid "$proto" || { log_error "Invalid protocol: $proto"; return 2; }
    debug_explain "Adding a $direction rule ($port/$proto) to this host's firewall; rule 'groups' match the PEER's certificate groups."
    prefix=".firewall.$direction"
    if ! yq -e '.firewall' "$config_file" >/dev/null 2>&1; then
        yq -i '.firewall = {}' "$config_file" || return 1
    fi
    if ! yq -e "$prefix" "$config_file" >/dev/null 2>&1; then
        yq -i "$prefix = []" "$config_file" || return 1
    fi
    yq -i "$prefix += [{}]" "$config_file" || return 1
    idx="$(yq "$prefix | length" "$config_file")"
    idx=$(( idx - 1 ))
    yq -i "${prefix}[$idx].port = \"$port\""  "$config_file" || return 1
    yq -i "${prefix}[$idx].proto = \"$proto\"" "$config_file" || return 1
    if [[ -n "$groups" ]]; then
        yq -i "${prefix}[$idx].groups = []" "$config_file" || return 1
        local IFS=','
        for g in $groups; do
            g="${g#"${g%%[![:space:]]*}"}"
            g="${g%"${g##*[![:space:]]}"}"
            [[ -n "$g" ]] && yq -i "${prefix}[$idx].groups += [\"$g\"]" "$config_file" || return 1
        done
    fi
    [[ -n "$host" ]] && yq -i "${prefix}[$idx].host = \"$host\"" "$config_file"
    [[ -n "$cidr" ]] && yq -i "${prefix}[$idx].cidr = \"$cidr\"" "$config_file"
    return 0
}

# firewall_apply_template <config> <template> <groups> [port] [proto]
# Non-interactive rule templates (also used by the TUI wrapper).
firewall_apply_template() {
    local config_file="$1" template="$2" groups="$3" port="${4:-any}" proto="${5:-any}"
    case "$template" in
        allow-any|allow-port)
            firewall_add_rule "$config_file" inbound "$port" "$proto" "$groups" ;;
        allow-ssh)
            firewall_add_rule "$config_file" inbound 22 tcp "$groups" ;;
        out-any)
            firewall_add_rule "$config_file" outbound "$port" "$proto" "$groups" ;;
        restrict)
            firewall_add_rule "$config_file" inbound "$port" "$proto" "$groups" || return 1
            yq -i '.firewall.inbound_action = "drop"' "$config_file" || return 1
            ;;
        *) log_error "Unknown firewall template: $template"; return 2 ;;
    esac
}

# Interactive wrapper: menu -> pick groups -> append the rule.
configure_firewall_templates() {
    local config_file="${FIREWALL_CONFIG_EDIT:-${NEBULA_DIR:-/etc/nebula}/config.yml}"
    local choice direction port proto groups summary
    while true; do
        choice="$(ui_menu "Firewall templates" "Group-based rules (added to the config being edited):" \
            allow-any  "Allow all from a group (inbound)" \
            allow-port "Allow a TCP/UDP port from a group (inbound)" \
            allow-ssh  "Allow SSH (tcp/22) from a group (inbound)" \
            out-any    "Allow all outbound to a group" \
            restrict   "Restrict inbound to one group (sets inbound_action: drop)" \
            back       "Go back")" || return 0
        [[ "$choice" == back ]] && break
        direction=inbound; port=any; proto=any
        case "$choice" in
            allow-port)
                port="$(ui_input "Allow port" "Port (e.g. 22, 51820, 200-300):")" || continue
                proto="$(ui_input "Allow port" "Protocol (tcp/udp):" "tcp")" || continue
                ;;
            allow-ssh) port=22; proto=tcp ;;
            out-any)   direction=outbound ;;
            allow-any|restrict) ;;
            *) continue ;;
        esac
        groups="$(firewall_pick_groups "")" || { log_info "Canceled."; continue; }
        if [[ -z "$groups" ]]; then
            log_warn "No groups selected - nothing was added."
            continue
        fi
        if firewall_apply_template "$config_file" "$choice" "$groups" "$port" "$proto"; then
            summary="$direction $port/$proto from [$groups]"
            [[ "$choice" == restrict ]] && summary+=" (inbound_action=drop)"
            log_success "Added: $summary"
        else
            log_error "Could not add the rule."
        fi
        ui_yesno "Firewall templates" "Add another rule from a template?" || break
    done
}

# _firewall_count_matching_certs <csv-groups> ; number of certs in any group.
_firewall_count_matching_certs() {
    local csv="$1" dir g
    local -a args=()
    dir="$(resolve_cert_dir)"
    local IFS=','
    for g in $csv; do
        g="${g#"${g%%[![:space:]]*}"}"
        g="${g%"${g##*[![:space:]]}"}"
        [[ -n "$g" ]] && args+=(--select "group:$g")
    done
    (( ${#args[@]} )) || { printf '0'; return 0; }
    if cert_select "$dir" "${args[@]}" >/dev/null 2>&1; then
        printf '%s' "${#SEL_FILES[@]}"
    else
        printf '0'
    fi
}

_firewall_explain_direction() {
    local config="$1" direction="$2" n i port proto host groups group cidr lcidr scope matched
    n="$(yq ".firewall.$direction | length" "$config" 2>/dev/null)"
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    printf '\n%s rules (%d):\n' "${direction^}" "$n"
    if (( n == 0 )); then
        printf '  (none)\n'
        return 0
    fi
    for (( i = 0; i < n; i++ )); do
        port="$(yq -r ".firewall.${direction}[$i].port  // \"any\"" "$config")"
        proto="$(yq -r ".firewall.${direction}[$i].proto // \"any\"" "$config")"
        host="$(yq -r ".firewall.${direction}[$i].host  // \"\"" "$config")"
        groups="$(yq -r ".firewall.${direction}[$i].groups // [] | join(\",\")" "$config")"
        # `group:` (singular) is the form used by batch-generated node configs.
        group="$(yq -r ".firewall.${direction}[$i].group // \"\"" "$config")"
        [[ -n "$group" ]] && groups="${groups:+$groups,}$group"
        cidr="$(yq -r ".firewall.${direction}[$i].cidr // \"\"" "$config")"
        lcidr="$(yq -r ".firewall.${direction}[$i].local_cidr // \"\"" "$config")"
        scope=""
        [[ -n "$groups" ]] && scope="groups [${groups//,/:}]"
        [[ -n "$host" && "$host" != "any" ]] && scope="${scope:+$scope, }host $host"
        [[ -n "$cidr" ]] && scope="${scope:+$scope, }cidr $cidr"
        [[ -n "$lcidr" ]] && scope="${scope:+$scope, }local $lcidr"
        [[ -z "$scope" ]] && scope="any peer"
        if [[ -n "$groups" ]]; then
            matched="$(_firewall_count_matching_certs "$groups")"
            scope+=" -> $matched cert(s) match"
        fi
        printf '  #%-2d %-8s %-6s  %s\n' "$i" "$port" "$proto" "$scope"
    done
}

# firewall_explain [config_file]
# Human-readable summary of this host's firewall (per-host by nature: rules
# match the peer's certificate groups). Read-only; asks for one elevated read
# only when the service-owned config is not readable.
firewall_explain() {
    local config="${1:-${NEBULA_DIR:-/etc/nebula}/config.yml}"
    require_yq_v4 || return 1
    local readable tmp=""
    readable="$(readable_nebula_config "$config")" || readable=""
    if [[ -z "$readable" ]]; then
        log_error "Cannot read Nebula config at $config (permission denied)."
        log_info "Approve the temporary sudo read when prompted, or pass --config with a readable copy."
        return 1
    fi
    [[ "$readable" != "$config" ]] && tmp="$readable"

    printf 'Nebula firewall: %s\n' "$config"
    printf 'Inbound default:  %s\n' "$(yq -r '.firewall.inbound_action  // "drop"'   "$readable")"
    printf 'Outbound default: %s\n' "$(yq -r '.firewall.outbound_action // "drop"' "$readable")"
    if declare -F relay_config_line >/dev/null; then
        printf 'Relay:            %s\n' "$(relay_config_line "$readable")"
        relay_check_config "$readable" || true
    fi
    _firewall_explain_direction "$readable" inbound
    _firewall_explain_direction "$readable" outbound

    local -A gcount=()
    local g c
    while IFS=$'\t' read -r g c; do
        [[ -n "$g" ]] && gcount["$g"]="$c"
    done < <(firewall_known_groups)
    if (( ${#gcount[@]} > 0 )); then
        printf '\nGroups in workspace:\n'
        for g in "${!gcount[@]}"; do
            printf '  %-20s %s cert(s)\n' "$g" "${gcount[$g]}"
        done | sort
    else
        printf '\nGroups in workspace: (none found)\n'
    fi

    # Rules referring to groups that no certificate carries are almost always a typo.
    local used
    used="$(yq -r '[.firewall.inbound[]?.groups[]?, .firewall.outbound[]?.groups[]?] | unique | .[]' "$readable" 2>/dev/null)"
    for g in $used; do
        [[ -n "$g" && -z "${gcount[$g]:-}" ]] && \
            log_warn "Group '$g' is used in a rule but no certificate in $(resolve_cert_dir) carries it."
    done
    [[ -n "$tmp" ]] && rm -f "$tmp"
    return 0
}

# firewall_diff_text <before> <work> [label] ; unified diff of the firewall
# section. Returns 0 (and prints the diff) when it changed, 1 when identical.
firewall_diff_text() {
    local src="$1" work="$2" label="${3:-$1}" a b
    a="$(mktemp)"; b="$(mktemp)" || return 1
    yq '.firewall // {}' "$src"  > "$a" 2>/dev/null
    yq '.firewall // {}' "$work" > "$b" 2>/dev/null
    if diff -q "$a" "$b" >/dev/null 2>&1; then
        rm -f "$a" "$b"
        return 1
    fi
    diff -u --label "before ($label)" --label "after" "$a" "$b" || true
    rm -f "$a" "$b"
    return 0
}

# firewall_commit_with_preview <before-file> <work> [source-label]
# Show the firewall diff and ask before saving. Returns 1 when declined.
firewall_commit_with_preview() {
    local before="$1" work="$2" label="${3:-$1}" diff_text
    diff_text="$(firewall_diff_text "$before" "$work" "$label")" || diff_text=""
    [[ -z "$diff_text" ]] && return 0
    ui_textbox "Firewall changes" "$diff_text"
    ui_yesno "Firewall" "Save these firewall changes to $label?"
}

# Headless CLI: nebula-manager firewall explain|groups ...
firewall_cli() {
    if [[ "${1:-}" == "-h" || "${1:-}" == "--help" || "${1:-}" == "help" ]]; then
        echo "Usage: nebula-manager firewall explain|groups [--nebula-config FILE] [--cert-dir DIR]" >&2
        echo "  explain  human-readable rules, defaults and group match counts (read-only)" >&2
        echo "  groups   certificate groups available to firewall rules, with counts" >&2
        return 0
    fi
    local sub="${1:-explain}"; shift || true
    local config="" cert_dir=""
    while (( $# )); do
        case "$1" in
            --nebula-config|-f) shift; config="${1:-}" ;;
            --nebula-config=*)  config="${1#*=}" ;;
            --config)      shift; config="${1:-}" ;;   # when called directly
            --config=*)    config="${1#*=}" ;;
            --cert-dir)    shift; cert_dir="${1:-}" ;;
            --cert-dir=*)  cert_dir="${1#*=}" ;;
            -h|--help)
                echo "Usage: nebula-manager firewall explain|groups [--nebula-config FILE] [--cert-dir DIR]" >&2
                echo "  explain  human-readable rules, defaults and group match counts (read-only)" >&2
                echo "  groups   certificate groups available to firewall rules, with counts" >&2
                return 0 ;;
            -*) log_error "Unknown option for 'firewall $sub': $1"; return 2 ;;
            *)  log_error "Unexpected argument for 'firewall $sub': $1"; return 2 ;;
        esac
        shift
    done
    [[ -n "$cert_dir" ]] && CERT_DIR_OVERRIDE="$cert_dir"
    case "$sub" in
        explain|show)
            firewall_explain "${config:-${NEBULA_DIR:-/etc/nebula}/config.yml}" ;;
        groups|list-groups)
            local out
            out="$(firewall_known_groups "${cert_dir:-$(resolve_cert_dir)}")"
            if [[ -z "$out" ]]; then
                log_warn "No certificate groups found in ${cert_dir:-$(resolve_cert_dir)}."
                return 1
            fi
            printf '%s\n' "$out" | awk -F'\t' '{ printf "%-20s %s cert(s)\n", $1, $2 }' ;;
        *) log_error "Unknown 'firewall' subcommand: $sub"; return 2 ;;
    esac
}

manage_firewall() {
    local source="${NEBULA_DIR:-/etc/nebula}/config.yml"
    [[ -f "$source" ]] || { log_error "Config file not found: $source"; return 1; }
    require_yq_v4 || return 1
    log_info "This edits the local service config. Per-node client configs live under Certificates > Node Client Configs."
    config_edit_begin "$source" || return 1
    local config_file="$CONFIG_EDIT_WORK"
    # Snapshot the pre-edit state: an in-place writable config is modified as we
    # go, so declining the final preview must restore this snapshot.
    local before_file
    before_file="$(mktemp)" || { config_edit_cancel; return 1; }
    cp "$config_file" "$before_file" || { rm -f "$before_file"; config_edit_cancel; return 1; }
    FIREWALL_CONFIG_EDIT="$config_file"
    local choice policy=""
    while true; do
        show_menu_header "$MENU_PATH" "Config" "Firewall"
        echo -e "        ${BOLD}${YELLOW}1.${RESET} $(get_icon 'left-arrow')Configure Inbound Rules ${GREEN}(Default Action: ${RED}$(yq -r ".firewall.inbound_action" "$config_file" 2>/dev/null)${GREEN})${RESET}"
        echo -e "        ${BOLD}${YELLOW}2.${RESET} $(get_icon 'right-arrow')Configure Outbound Rules ${GREEN}(Default Action: ${RED}$(yq -r ".firewall.outbound_action" "$config_file" 2>/dev/null)${GREEN})${RESET}"
        echo -e "        ${BOLD}${YELLOW}3.${RESET} $(get_icon 'security')Configure General Firewall Settings"
        echo -e "        ${BOLD}${YELLOW}4.${RESET} $(get_icon 'create')Add a group-based rule from a template"
        echo -e "        ${BOLD}${YELLOW}5.${RESET} $(get_icon 'inspect')Show the effective policy (read-only)"
        echo -e "        ${BOLD}${YELLOW}6.${RESET} $(get_icon 'package')Policy packs (create / apply / export)"
        echo -e "        ${BOLD}${YELLOW}7.${RESET} $(get_icon 'back')${BOLD}Go Back${RESET}"
        read -p "$(show_status 'question') Choose an option [1-7, Enter=Back]: " choice
        case "$choice" in
            ""|b|B|back|Back|BACK|..|q|Q|quit|Quit|QUIT) break ;;
            1) configure_inbound_rules ;;
            2) configure_outbound_rules ;;
            3) configure_firewall_settings ;;
            4) configure_firewall_templates ;;
            5)
                policy="$(firewall_explain "$config_file")"
                if [[ -n "$policy" ]]; then ui_textbox "Firewall policy" "$policy"; fi
                ;;
            6) policy_manage_tui "$config_file" ;;
            7) break ;;
            *) log_error "Invalid option. Please choose again." ;;
        esac
    done
    FIREWALL_CONFIG_EDIT=""
    if ! firewall_commit_with_preview "$before_file" "$config_file" "$source"; then
        if [[ "$config_file" == "$source" ]]; then
            cp "$before_file" "$source" 2>/dev/null || true
        fi
        rm -f "$before_file"
        config_edit_cancel
        log_info "Canceled - the config was not changed."
        return 0
    fi
    rm -f "$before_file"
    config_edit_commit || return 1
    check_nebula_config "$source" "error"
}

configure_firewall_settings() {
    local config_file="${FIREWALL_CONFIG_EDIT:-${NEBULA_DIR:-/etc/nebula}/config.yml}"
    echo -e "\n$(show_status 'info') ${YELLOW}Configuring ${CYAN}general firewall settings${RESET}. Press Enter to skip a setting."
    local key current input
    for key in outbound_action inbound_action; do
        current=$(yq -r ".firewall.$key" "$config_file")
        read -rp "$(printf "${YELLOW}firewall.$key${RESET} [${CYAN}%s${RESET}]: " "$current")" input
        [[ -n "$input" ]] && yq -i ".firewall.$key = \"$input\"" "$config_file"
    done
    echo -e "${YELLOW}Edit conntrack timeouts (press Enter to skip):${RESET}"
    for key in tcp_timeout udp_timeout default_timeout; do
        current=$(yq -r ".firewall.conntrack.$key" "$config_file")
        read -rp "$(printf "${YELLOW}firewall.conntrack.$key${RESET} [${CYAN}%s${RESET}]: " "$current")" input
        [[ -n "$input" ]] && yq -i ".firewall.conntrack.$key = \"$input\"" "$config_file"
    done
}

configure_inbound_rules() {
    local config_file="${FIREWALL_CONFIG_EDIT:-${NEBULA_DIR:-/etc/nebula}/config.yml}"
    local table_width=115
    while true; do
        echo -e "\n${CYAN}Current Inbound Rules:                                                                       ${GREEN}[Default Action: ${RED}$(yq -r ".firewall.inbound_action" "$config_file")${GREEN}]${RESET}"
        printf "${CYAN}%${table_width}s${RESET}\n" | tr ' ' '-'
        printf "${BOLD}${YELLOW} %-4s | %-8s | %-6s | %-15s | %-20s | %-20s | %-20s ${RESET}\n" "Idx" "Port" "Proto" "Host" "Group(s)" "CIDR" "Local CIDR"
        printf "${CYAN}%${table_width}s${RESET}\n" | tr ' ' '-'
        local rule_count i port proto host groups cidr local_cidr
        rule_count=$(yq '.firewall.inbound | length' "$config_file")
        for ((i = 0; i < rule_count; i++)); do
            port=$(yq -r ".firewall.inbound[$i].port // \"any\"" "$config_file")
            proto=$(yq -r ".firewall.inbound[$i].proto // \"any\"" "$config_file")
            host=$(yq -r ".firewall.inbound[$i].host // \"any\"" "$config_file")
            groups=$(yq -r ".firewall.inbound[$i].groups // [] | join(\":\")" "$config_file")
            cidr=$(yq -r ".firewall.inbound[$i].cidr // \"\"" "$config_file")
            local_cidr=$(yq -r ".firewall.inbound[$i].local_cidr // \"\"" "$config_file")
            printf " %-4s | %-8s | %-6s | %-15s | %-20s | %-20s | %-20s \n" \
                "$i" "$port" "$proto" "$host" "$(maxlen "$groups" 20)" "$(maxlen "$cidr" 20)" "$(maxlen "$local_cidr" 20)"
        done
        printf "${CYAN}%${table_width}s${RESET}\n" | tr ' ' '-'
        read -rp "$(show_status 'question') Modify inbound rules? (add/delete/edit/skip): " action
        case "$action" in
            add) _edit_firewall_rule append "$config_file" inbound && log_success "Rule added successfully." ;;
            delete)
                read -rp "Enter rule index to delete: " index
                if [[ "$index" =~ ^[0-9]+$ ]]; then
                    yq -i "del(.firewall.inbound[$index])" "$config_file" && log_success "Rule $index deleted successfully."
                else log_error "Invalid index."; fi ;;
            edit)
                read -rp "Enter rule index to edit: " index
                if [[ "$index" =~ ^[0-9]+$ ]]; then
                    _edit_firewall_rule "$index" "$config_file" inbound && log_success "Rule $index edited successfully."
                else log_error "Invalid index."; fi ;;
            skip|*) break ;;
        esac
    done
}

configure_outbound_rules() {
    local config_file="${FIREWALL_CONFIG_EDIT:-${NEBULA_DIR:-/etc/nebula}/config.yml}"
    local table_width=115
    while true; do
        echo -e "\n${CYAN}Current Outbound Rules:                                                                       ${GREEN}[Default Action: ${RED}$(yq -r ".firewall.outbound_action" "$config_file")${GREEN}]${RESET}"
        printf "${CYAN}%${table_width}s${RESET}\n" | tr ' ' '-'
        printf "${BOLD}${YELLOW} %-4s | %-8s | %-6s | %-15s | %-20s | %-20s | %-20s ${RESET}\n" "Idx" "Port" "Proto" "Host" "Group(s)" "CIDR" "Local CIDR"
        printf "${CYAN}%${table_width}s${RESET}\n" | tr ' ' '-'
        local rule_count i port proto host groups cidr local_cidr
        rule_count=$(yq '.firewall.outbound | length' "$config_file")
        for ((i = 0; i < rule_count; i++)); do
            port=$(yq -r ".firewall.outbound[$i].port // \"any\"" "$config_file")
            proto=$(yq -r ".firewall.outbound[$i].proto // \"any\"" "$config_file")
            host=$(yq -r ".firewall.outbound[$i].host // \"any\"" "$config_file")
            groups=$(yq -r ".firewall.outbound[$i].groups // [] | join(\":\")" "$config_file")
            cidr=$(yq -r ".firewall.outbound[$i].cidr // \"\"" "$config_file")
            local_cidr=$(yq -r ".firewall.outbound[$i].local_cidr // \"\"" "$config_file")
            printf " %-4s | %-8s | %-6s | %-15s | %-20s | %-20s | %-20s \n" \
                "$i" "$port" "$proto" "$host" "$(maxlen "$groups" 20)" "$(maxlen "$cidr" 20)" "$(maxlen "$local_cidr" 20)"
        done
        printf "${CYAN}%${table_width}s${RESET}\n" | tr ' ' '-'
        read -rp "$(show_status 'question') Modify outbound rules? (add/delete/edit/skip): " action
        case "$action" in
            add) _edit_firewall_rule append "$config_file" outbound && log_success "Rule added successfully." ;;
            delete)
                read -rp "Enter rule index to delete: " index
                if [[ "$index" =~ ^[0-9]+$ ]]; then
                    yq -i "del(.firewall.outbound[$index])" "$config_file" && log_success "Rule $index deleted successfully."
                else log_error "Invalid index."; fi ;;
            edit)
                read -rp "Enter rule index to edit: " index
                if [[ "$index" =~ ^[0-9]+$ ]]; then
                    _edit_firewall_rule "$index" "$config_file" outbound && log_success "Rule $index edited successfully."
                else log_error "Invalid index."; fi ;;
            skip|*) break ;;
        esac
    done
}

_edit_firewall_rule() {
    local index="$1" config_file="$2" direction="${3:-inbound}"
    local prefix=".firewall.$direction" is_new=0
    declare -A rule_fields=(
        [port]="Port (e.g. 80, 200-300, any, fragment)"
        [proto]="Protocol (any, tcp, udp, icmp)"
        [host]="Host (e.g. any or hostname)"
        [cidr]="Remote CIDR (e.g. 0.0.0.0/0 or ::/0)"
        [local_cidr]="Local CIDR (e.g. 192.168.1.0/24)"
    )
    if [[ "$index" == "append" ]]; then
        is_new=1
        if ! yq -e "$prefix" "$config_file" >/dev/null 2>&1; then
            yq -i "$prefix = []" "$config_file"
        fi
        index=$(yq "$prefix | length" "$config_file")
        yq -i "$prefix += [{}]" "$config_file"
    fi
    echo -e "$(show_status 'info') ${YELLOW}Configuring ${CYAN}$direction firewall${RESET}."
    echo -e "${YELLOW}Instructions:${RESET} Press Enter to skip a setting, or enter '-' to delete a field (except for port and proto)."
    local field current input
    for field in port proto host cidr local_cidr; do
        current=$(yq -r "${prefix}[${index}].${field} // \"\"" "$config_file")
        input=""
        while true; do
            printf "${YELLOW}%s${RESET} [${CYAN}%s${RESET}]: " "${rule_fields[$field]}" "$current"
            read input
            if [[ "$is_new" -eq 1 && -z "$input" && ( "$field" == "port" || "$field" == "proto" ) ]]; then
                log_error "${field^} cannot be empty for new rules."; continue
            fi
            [[ -z "$input" ]] && break
            if [[ "$input" == "-" ]]; then
                if [[ "$field" == "port" || "$field" == "proto" ]]; then
                    log_error "Cannot delete required field: $field"; continue
                else
                    yq -i "del(${prefix}[${index}].${field})" "$config_file"; break
                fi
            fi
            case "$field" in
                port)  [[ "$input" =~ ^(any|fragment|[0-9]+(-[0-9]+)?)$ ]] && break ;;
                proto) [[ "$input" =~ ^(any|tcp|udp|icmp)$ ]] && break ;;
                host)  [[ "$input" == "any" || "$input" =~ ^[a-zA-Z0-9._-]+$ ]] && break ;;
                cidr|local_cidr) [[ "$input" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]+$ || "$input" == "::/0" ]] && break ;;
            esac
            log_error "Invalid ${field}. Try again."
        done
        if [[ "$input" == "-" ]]; then
            yq -i "del(${prefix}[${index}].${field})" "$config_file"
        elif [[ -n "$input" ]]; then
            yq -i "${prefix}[${index}].${field} = \"$input\"" "$config_file"
        fi
    done
    local current_groups picked
    current_groups=$(yq -r "${prefix}[${index}].groups // [] | join(\",\")" "$config_file")
    echo -e "${YELLOW}Peer groups${RESET} (current: ${CYAN}${current_groups:-none}${RESET})"
    picked="$(firewall_pick_groups "$current_groups")" || {
        log_info "Keeping the current groups."
        picked="$current_groups"
    }
    if [[ -z "$picked" ]]; then
        yq -i "del(${prefix}[${index}].groups)" "$config_file"
    else
        yq -i "${prefix}[${index}].groups = []" "$config_file"
        local -a groups; IFS=',' read -ra groups <<< "$picked"
        local g
        for g in "${groups[@]}"; do
            [[ -n "$g" ]] && yq -i "${prefix}[${index}].groups += [\"$g\"]" "$config_file"
        done
    fi
    check_nebula_config "$config_file" "error" "${CONFIG_EDIT_SOURCE:-$config_file}"
    return 0
}

edit_nebula_config() {
    local source="${NEBULA_DIR:-/etc/nebula}/config.yml"
    [[ -f "$source" ]] || { log_error "Config file not found: $source"; return 1; }
    require_yq_v4 || return 1
    config_edit_begin "$source" || return 1
    local config_file="$CONFIG_EDIT_WORK"
    echo -e "$(show_status 'info') ${YELLOW}Configuring ${CYAN}$source${RESET}. Press Enter to skip a setting."
    local key current input
    for key in ca cert key disconnect_invalid; do
        current=$(yq -r ".pki.$key" "$config_file")
        read -rp "$(printf "${YELLOW}pki.$key${RESET} [${CYAN}%s${RESET}]: " "$current")" input
        [[ -n "$input" ]] && yq -i ".pki.$key = \"$input\"" "$config_file"
    done

    echo -e "${YELLOW}Editing static_host_map entries.${RESET}"
    local -a shm_keys; mapfile -t shm_keys < <(yq -r '.static_host_map | keys[]?' "$config_file")
    if ((${#shm_keys[@]})); then
        echo -e "${CYAN}Current entries:${RESET}"
        local val
        for key in "${shm_keys[@]}"; do
            val=$(yq -r ".static_host_map[\"$key\"][]" "$config_file")
            echo -e "  ${WHITE}$key => $val${RESET}"
        done
        read -rp "$(printf "${YELLOW}Delete static_host_map IPs (comma-separated), or press Enter to skip:${RESET} ")" del_input
        if [[ -n "$del_input" ]]; then
            local -a DEL; IFS=',' read -ra DEL <<< "$del_input"
            local ip trimmed
            for ip in "${DEL[@]}"; do
                trimmed=$(echo "$ip" | xargs)
                yq -i "del(.static_host_map.\"$trimmed\")" "$config_file"
            done
            log_success "Deleted specified entries."
        fi
    else
        echo -e "${CYAN}(No current entries)${RESET}"
    fi
    echo -e "${YELLOW}Add new static_host_map entries. Leave internal IP blank to stop.${RESET}"
    local i=1 ip pub port
    while true; do
        read -rp "$(printf "${YELLOW}static_host_map [$i] - internal Nebula IP:${RESET} ")" ip
        [[ -z "$ip" ]] && break
        read -rp "$(printf "${YELLOW}Public IP of $ip:${RESET} ")" pub
        read -rp "$(printf "${YELLOW}Port of $ip:${RESET} ")" port
        [[ -n "$pub" && -n "$port" ]] && yq -i ".static_host_map.\"$ip\" = [\"$pub:$port\"]" "$config_file"
        ((i++))
    done

    for key in am_lighthouse interval; do
        current=$(yq -r ".lighthouse.$key" "$config_file")
        read -rp "$(printf "${YELLOW}lighthouse.$key${RESET} [${CYAN}%s${RESET}]: " "$current")" input
        [[ -n "$input" ]] && yq -i ".lighthouse.$key = $input" "$config_file"
    done

    echo -e "${YELLOW}Editing lighthouse.hosts list.${RESET}"
    local -a current_hosts; mapfile -t current_hosts < <(yq -r '.lighthouse.hosts[]?' "$config_file")
    if ((${#current_hosts[@]})); then
        echo -e "${CYAN}Current lighthouse.hosts:${RESET}"
        for i in "${!current_hosts[@]}"; do
            echo -e "  [${i}] ${WHITE}${current_hosts[i]}${RESET}"
        done
        read -rp "$(printf "${YELLOW}Enter indices to delete (comma-separated), or press Enter to skip:${RESET} ")" del_input
        if [[ -n "$del_input" ]]; then
            local -a del_indices new_hosts; IFS=',' read -ra del_indices <<< "$del_input"
            new_hosts=()
            local skip d
            for i in "${!current_hosts[@]}"; do
                skip=false
                for d in "${del_indices[@]}"; do [[ "$i" -eq "$d" ]] && skip=true && break; done
                $skip || new_hosts+=("${current_hosts[i]}")
            done
            yq -i '.lighthouse.hosts = []' "$config_file"
            local host
            for host in "${new_hosts[@]}"; do yq -i ".lighthouse.hosts += [\"$host\"]" "$config_file"; done
        fi
    else
        echo -e "${CYAN}(No current entries)${RESET}"
    fi
    read -rp "$(printf "${YELLOW}Add lighthouse host IPs (comma-separated), or press Enter to skip:${RESET} ")" input
    if [[ -n "$input" ]]; then
        local -a HOSTS trimmed_h; IFS=',' read -ra HOSTS <<< "$input"
        local host trimmed
        for host in "${HOSTS[@]}"; do
            trimmed=$(echo "$host" | xargs)
            [[ -n "$trimmed" ]] && yq -i ".lighthouse.hosts += [\"$trimmed\"]" "$config_file"
        done
    fi

    for key in host port; do
        current=$(yq -r ".listen.$key" "$config_file")
        read -rp "$(printf "${YELLOW}listen.$key${RESET} [${CYAN}%s${RESET}]: " "$current")" input
        [[ -n "$input" ]] && yq -i ".listen.$key = \"$input\"" "$config_file"
    done

    current=$(yq -r ".punchy.punch" "$config_file")
    read -rp "$(printf "${YELLOW}punchy.punch${RESET} [${CYAN}%s${RESET}]: " "$current")" input
    [[ -n "$input" ]] && yq -i ".punchy.punch = $input" "$config_file"

    current=$(yq -r ".relay.am_relay" "$config_file")
    read -rp "$(printf "${YELLOW}relay.am_relay${RESET} [${CYAN}%s${RESET}]: " "$current")" input
    [[ -n "$input" ]] && yq -i ".relay.am_relay = $input" "$config_file"

    current=$(yq -r ".relay.use_relays" "$config_file")
    read -rp "$(printf "${YELLOW}relay.use_relays${RESET} [${CYAN}%s${RESET}]: " "$current")" input
    [[ -n "$input" ]] && yq -i ".relay.use_relays = $input" "$config_file"

    echo -e "${YELLOW}Editing relay.relays list.${RESET}"
    local -a current_relays; mapfile -t current_relays < <(yq -r '.relay.relays[]?' "$config_file")
    if ((${#current_relays[@]})); then
        echo -e "${CYAN}Current relay.relays:${RESET}"
        for i in "${!current_relays[@]}"; do
            echo -e "  [${i}] ${WHITE}${current_relays[i]}${RESET}"
        done
        read -rp "$(printf "${YELLOW}Enter indices to delete (comma-separated), or press Enter to skip:${RESET} ")" del_input
        if [[ -n "$del_input" ]]; then
            local -a del_indices new_relays; IFS=',' read -ra del_indices <<< "$del_input"
            new_relays=()
            local skip d
            for i in "${!current_relays[@]}"; do
                skip=false
                for d in "${del_indices[@]}"; do [[ "$i" -eq "$d" ]] && skip=true && break; done
                $skip || new_relays+=("${current_relays[i]}")
            done
            yq -i '.relay.relays = []' "$config_file"
            local relay
            for relay in "${new_relays[@]}"; do yq -i ".relay.relays += [\"$relay\"]" "$config_file"; done
        fi
    fi
    read -rp "$(printf "${YELLOW}Add relay IPs (comma-separated), or press Enter to skip:${RESET} ")" input
    if [[ -n "$input" ]]; then
        local -a RELAYS; IFS=',' read -ra RELAYS <<< "$input"
        local relay trimmed
        for relay in "${RELAYS[@]}"; do
            trimmed=$(echo "$relay" | xargs)
            [[ -n "$trimmed" ]] && yq -i ".relay.relays += [\"$trimmed\"]" "$config_file"
        done
    fi

    current=$(yq -r ".tun.dev" "$config_file")
    read -rp "$(printf "${YELLOW}tun.dev${RESET} [${CYAN}%s${RESET}]: " "$current")" input
    [[ -n "$input" ]] && yq -i ".tun.dev = \"$input\"" "$config_file"

    log_success "Finished updating ${CYAN}$source${RESET}."
    config_edit_commit || return 1
    check_nebula_config "$source" "error"
}

###################################################################
######################### Name resolution ########################
###################################################################
# Nebula's own DNS runs on a lighthouse (`serve_dns`). Clients still need their
# OS resolver pointed at the lighthouse's overlay IP. These helpers do both and
# explain the limitation (a lighthouse only knows hosts it has seen since boot).

_dns_config_source() { printf '%s\n' "${NEBULA_DIR:-/etc/nebula}/config.yml"; }

_dns_role() {
    local cfg="$1"
    if grep -qE '^[[:space:]]*am_lighthouse:[[:space:]]*true' "$cfg" 2>/dev/null; then
        printf 'lighthouse\n'
    else
        printf 'client\n'
    fi
}

_dns_static_ips() {
    awk '
        { sub(/\r$/, "") }
        /^[[:space:]]*#/ { next }
        /^[^[:space:]]/ { insec = ($0 ~ /^static_host_map:[[:space:]]*$/); next }
        !insec { next }
        /^[[:space:]]*"?[0-9A-Fa-f:.]+"?[[:space:]]*:/ {
            k = $0; sub(/^[[:space:]]*"/, "", k); sub(/".*/, "", k); sub(/[[:space:]]*:.*/, "", k)
            print k
        }' "$1" 2>/dev/null
}

# Lighthouse overlay IPs: lighthouse.hosts first, then static_host_map keys.
_dns_lh_ips() {
    local cfg="$1" ip
    local -a ips=()
    if declare -F _pki_lh_hosts >/dev/null 2>&1; then
        while IFS= read -r ip; do [[ -n "$ip" ]] && ips+=("$ip"); done < <(_pki_lh_hosts "$cfg")
    fi
    if (( ${#ips[@]} == 0 )); then
        while IFS= read -r ip; do [[ -n "$ip" ]] && ips+=("$ip"); done < <(_dns_static_ips "$cfg")
    fi
    (( ${#ips[@]} )) && printf '%s\n' "${ips[@]}" | awk 'NF && !seen[$0]++'
}

# Mesh DNS suffix from the local client certificate name (e.g. theprof.mesh).
_dns_mesh_domain() {
    local cfg="$1" cert name
    cert="$(awk -F: '/^[[:space:]]*cert[[:space:]]*:/ {gsub(/\r|\n|"/,"",$2); gsub(/^[ \t]+|[ \t]+$/,"",$2); print $2; exit}' "$cfg" 2>/dev/null)"
    [[ -n "$cert" ]] || return 0
    name="$(basename "$cert")"
    name="${name%.*}"
    [[ "$name" == *.* ]] && printf '%s\n' "${name#*.}"
}

# _dns_workspace_config <live-config> ; when the live config is service-owned
# (0600 nobody/root) fall back to the workspace copy next to the certificate.
# The .crt is world-readable, so its name identifies the node.
_dns_workspace_config() {
    local live="$1" dir cert name store
    dir="$(dirname "$live")"
    for cert in "$dir"/*.crt; do
        [[ -f "$cert" ]] || continue
        name="$(basename "$cert" .crt)"
        [[ "$name" == "ca" ]] && continue
        store="$(resolve_cert_dir 2>/dev/null)/$name.yml"
        [[ -f "$store" ]] && { printf '%s\n' "$store"; return 0; }
    done
    return 1
}

# _dns_global_resolver_file <ip> ; file under resolved.conf(.d) that still
# points the resolver at this mesh DNS server *globally* (legacy shape: makes
# every lookup depend on the tunnel instead of only the mesh suffix).
_dns_global_resolver_file() {
    local ip="$1" f dir="${NEBULA_RESOLVED_DIR:-/etc/systemd}"
    [[ -n "$ip" ]] || return 1
    for f in "$dir/resolved.conf" "$dir"/resolved.conf.d/*.conf; do
        [[ -f "$f" ]] || continue
        # One DNS= line, comma/space separated entries (e.g. "DNS=10.100.0.1 1.1.1.1").
        if grep -E '^[[:space:]]*DNS=' "$f" 2>/dev/null \
                | sed 's/^[[:space:]]*DNS=//' | tr ', ' '\n\n' \
                | grep -qxF -- "$ip"; then
            printf '%s\n' "$f"; return 0
        fi
    done
    return 1
}

dns_status() {
    local source; source="$(_dns_config_source)"
    [[ -f "$source" ]] || { log_error "Nebula config not found: $source"; return 1; }
    local cfg tmp="" note=""
    cfg="$(readable_nebula_config "$source" 2>/dev/null || true)"
    if [[ -z "$cfg" || ! -f "$cfg" ]]; then
        local ws
        if ws="$(_dns_workspace_config "$source")"; then
            cfg="$ws"
            note=" (workspace copy - the live file is service-owned)"
        else
            log_error "Cannot read Nebula config at $source."
            log_info "Run from a terminal with sudo once, or keep <name>.yml in the certificate workspace."
            return 1
        fi
    elif [[ "$cfg" != "$source" ]]; then
        # readable_nebula_config returned a temporary copy; remove it at the end.
        tmp="$cfg"
    fi
    local role iface ip domain lh
    role="$(_dns_role "$cfg")"
    iface="$(iface_from_config "$cfg")"; iface="${iface:-nebula1}"
    ip="$(iface_ip "$iface" 2>/dev/null | cut -d/ -f1)"
    domain="$(_dns_mesh_domain "$cfg")"
    lh="$(_dns_lh_ips "$cfg" | paste -sd, -)"
    printf 'Config:       %s%s\n' "$source" "$note"
    printf 'Role:         %s\n' "$role"
    printf 'Interface:    %s%s\n' "$iface" "${ip:+ ($ip)}"
    printf 'Lighthouse:   %s\n' "${lh:-none}"
    printf 'Mesh domain:  %s\n' "${domain:-unknown}"
    local _lh_ip _gfile
    for _lh_ip in ${lh//,/ }; do
        if _gfile="$(_dns_global_resolver_file "$_lh_ip")"; then
            printf 'Global DNS:   %s in %s (legacy global entry - every lookup waits for the tunnel; prefer per-link DNS)\n' "$_lh_ip" "$_gfile"
            break
        fi
    done
    if [[ "$role" == lighthouse ]]; then
        printf 'serve_dns:    %s\n' "$(grep -qE '^[[:space:]]*serve_dns:[[:space:]]*true' "$cfg" && echo enabled || echo disabled)"
    elif command -v resolvectl >/dev/null 2>&1; then
        local dns_list domain_list hook
        dns_list="$(resolvectl dns "$iface" 2>/dev/null | sed -n 's/^[[:space:]]*Link[^:]*:[[:space:]]*//p' | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
        domain_list="$(resolvectl domain "$iface" 2>/dev/null | sed -n 's/^[[:space:]]*Link[^:]*:[[:space:]]*//p' | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
        printf 'Resolver DNS: %s\n' "${dns_list:-<not configured>}"
        printf 'DNS suffix:   %s\n' "${domain_list:-<not configured>}"
        if command -v systemctl >/dev/null 2>&1 && systemctl cat nebula-manager-resolved.service >/dev/null 2>&1; then
            hook="installed"
            systemctl is-enabled --quiet nebula-manager-resolved.service 2>/dev/null && hook="installed (enabled)"
        else
            hook="not installed"
        fi
        printf 'Boot hook:    %s\n' "$hook"
    else
        printf 'resolvectl:   not installed\n'
    fi
    [[ -n "$tmp" ]] && rm -f "$tmp"
    return 0
}

_dns_offer_restart() {
    local service; service="$(basename "${NEBULA_SERVICE:-nebula.service}")"
    command -v systemctl >/dev/null 2>&1 || return 0
    [[ -t 0 && "${NEBULA_NO_PROMPT:-0}" != 1 ]] || return 0
    ui_yesno "Restart Nebula" "Restart $service now to apply the DNS settings?" || return 0
    elevate_why "restart the Nebula service ($service)" systemctl restart "$service" \
        && log_success "Restarted $service."
}

# Lighthouse: turn on serve_dns and allow UDP/53 through the Nebula firewall.
configure_lighthouse_dns() {
    local source; source="$(_dns_config_source)"
    [[ -f "$source" ]] || { log_error "Nebula config not found: $source"; return 1; }
    require_yq_v4 || return 1

    local r; r="$(readable_nebula_config "$source")" || {
        log_error "Cannot read Nebula config at $source."
        return 1
    }
    if [[ "$(_dns_role "$r")" != lighthouse ]]; then
        [[ "$r" != "$source" ]] && rm -f "$r"
        log_error "This node is not a lighthouse (am_lighthouse is not true)."
        log_info "Run this on the lighthouse host (for example vps) instead."
        return 1
    fi
    [[ "$r" != "$source" ]] && rm -f "$r"

    config_edit_begin "$source" || return 1
    local cfg="$CONFIG_EDIT_WORK" iface ip count
    iface="$(iface_from_config "$cfg")"; iface="${iface:-nebula1}"
    ip="$(iface_ip "$iface" 2>/dev/null | cut -d/ -f1)"
    if [[ -z "$ip" ]]; then ip="0.0.0.0"; fi

    if ! yq -i '.lighthouse.serve_dns = true' "$cfg"; then config_edit_cancel; return 1; fi
    if ! yq -i ".lighthouse.dns.host = \"$ip\"" "$cfg"; then config_edit_cancel; return 1; fi
    if ! yq -i '.lighthouse.dns.port = 53' "$cfg"; then config_edit_cancel; return 1; fi

    count="$(yq -r '[.firewall.inbound[]? | select((.port|tostring) == "53" and .proto == "udp")] | length' "$cfg" 2>/dev/null)"
    if [[ "${count:-0}" == "0" ]]; then
        if ! yq -i '.firewall.inbound += [{"port": 53, "proto": "udp", "group": "any"}]' "$cfg"; then
            config_edit_cancel; return 1
        fi
    fi

    config_edit_commit || return 1
    log_success "Lighthouse DNS enabled (bind ${ip}:53, firewall allows UDP/53)."
    [[ "$ip" == "0.0.0.0" ]] && log_warn "Could not detect the overlay IP; DNS binds all interfaces. Set lighthouse.dns.host manually if needed."
    _dns_offer_restart
}

# _dns_unit_ident <value> ; values that may be interpolated into the unit's
# `sh -c` line must not carry spaces or shell metacharacters.
_dns_unit_ident() {
    [[ "$1" =~ ^[A-Za-z0-9._:@/-]+$ ]]
}

# Print the body of the oneshot unit that reapplies per-interface DNS.
#
# Lifecycle: the per-link resolvectl settings live on the tun device, which
# nebula re-creates on every start. Binding the hook to the unit (BindsTo +
# PartOf + WantedBy) is what makes it run again on start AND restart; the
# interface-readiness loop replaces the old fixed `sleep 2`, because
# nebula.service is Type=simple and returns before the device exists.
_dns_resolved_unit_body() {
    local iface="$1" domain="$2" rc="$3" service="$4"; shift 4
    local -a ips=("$@")
    local ip_bin
    ip_bin="$(command -v ip 2>/dev/null || echo /sbin/ip)"
    printf '[Unit]\n'
    printf 'Description=Apply Nebula DNS settings to systemd-resolved\n'
    printf 'After=%s\n' "$service"
    printf 'BindsTo=%s\n' "$service"
    printf 'PartOf=%s\n\n' "$service"
    printf '[Service]\n'
    printf 'Type=oneshot\n'
    printf 'RemainAfterExit=yes\n'
    printf "ExecStart=/bin/sh -c 'i=0; while [ \$i -lt 10 ]; do %s link show %s >/dev/null 2>&1 && break; i=\$((i+1)); sleep 0.5; done; %s dns %s %s && %s domain %s ~%s'\n\n" \
        "$ip_bin" "$iface" "$rc" "$iface" "${ips[*]}" "$rc" "$iface" "$domain"
    printf '[Install]\n'
    printf 'WantedBy=%s\n' "$service"
}

# After any nebula restart the tun device (and its per-link DNS settings) is
# new. Units installed by this version carry PartOf=nebula.service, so systemd
# restarts them with the service; older hosts need an explicit nudge.
dns_reapply_after_restart() {
    command -v systemctl >/dev/null 2>&1 || return 0
    systemctl cat nebula-manager-resolved.service >/dev/null 2>&1 || return 0
    elevate_why "reapply the Nebula DNS settings after the restart" \
        systemctl restart nebula-manager-resolved.service >/dev/null 2>&1 || true
    return 0
}

# Install a oneshot unit that reapplies per-interface DNS after Nebula starts.
_dns_install_resolved_unit() {
    local iface="$1" domain="$2"; shift 2
    local -a ips=("$@")
    local rc; rc="$(command -v resolvectl)"
    local service; service="$(basename "${NEBULA_SERVICE:-nebula.service}")"
    local v
    for v in "$iface" "$domain" "$service" "$rc" "${ips[@]}"; do
        _dns_unit_ident "$v" || {
            log_error "Refusing to build the DNS unit from an unsafe value: '$v'"
            return 1
        }
    done
    local tmp; tmp="$(mktemp)"
    _dns_resolved_unit_body "$iface" "$domain" "$rc" "$service" "${ips[@]}" > "$tmp"
    local dest="/etc/systemd/system/nebula-manager-resolved.service"
    if ! elevate_why "install the Nebula DNS resolver unit ($dest)" cp "$tmp" "$dest"; then
        rm -f "$tmp"; return 1
    fi
    rm -f "$tmp"
    # 0600 from mktemp would make systemd complain about a world-inaccessible unit.
    elevate_why "make the Nebula DNS unit readable ($dest)" chmod 0644 "$dest" || return 1
    elevate_why "reload systemd for the Nebula DNS unit" systemctl daemon-reload || return 1
    # Drop install links from an older version (WantedBy=multi-user.target), so
    # the hook is not started twice and only follows the service.
    elevate_why "reset the Nebula DNS unit's install links" \
        systemctl disable nebula-manager-resolved.service >/dev/null 2>&1 || true
    elevate_why "enable and start the Nebula DNS unit" systemctl enable --now nebula-manager-resolved.service || return 1
    log_success "Installed $dest (runs with $service: on start and on every restart)."
}

# Client: point systemd-resolved at the lighthouse for the mesh DNS suffix.
# --persist installs the boot hook without asking.
configure_client_dns() {
    local persist=0
    [[ "${1:-}" == "--persist" ]] && persist=1
    local source; source="$(_dns_config_source)"
    [[ -f "$source" ]] || { log_error "Nebula config not found: $source"; return 1; }
    local cfg; cfg="$(readable_nebula_config "$source")" || {
        log_error "Cannot read Nebula config at $source."
        return 1
    }
    local tmp=""; [[ "$cfg" != "$source" ]] && tmp="$cfg"
    local role iface domain ip
    role="$(_dns_role "$cfg")"
    iface="$(iface_from_config "$cfg")"; iface="${iface:-nebula1}"
    domain="$(_dns_mesh_domain "$cfg")"
    local -a lh=()
    while IFS= read -r ip; do [[ -n "$ip" ]] && lh+=("$ip"); done < <(_dns_lh_ips "$cfg")
    [[ -n "$tmp" ]] && rm -f "$tmp"

    if [[ "$role" == lighthouse ]]; then
        log_info "This node is a lighthouse - enable serving DNS instead (same menu)."
        return 1
    fi
    if (( ${#lh[@]} == 0 )); then
        log_error "No lighthouse overlay IPs found in $source (lighthouse.hosts/static_host_map)."
        return 1
    fi
    if [[ -z "$domain" ]]; then
        read -rp "$(show_status 'question') Mesh DNS suffix to route (e.g. example.mesh): " domain
        [[ -z "$domain" ]] && return 1
    fi
    if ! command -v resolvectl >/dev/null 2>&1; then
        log_error "resolvectl (systemd-resolved) is not installed."
        log_info "Configure ${lh[0]} as DNS for $iface in your OS, or use /etc/hosts."
        return 1
    fi
    if ! iface_is_up "$iface"; then
        log_error "Interface $iface is not up. Start Nebula first (Maintenance > Toggle)."
        return 1
    fi

    elevate_why "point systemd-resolved at the Nebula lighthouse DNS" resolvectl dns "$iface" "${lh[@]}" || return 1
    elevate_why "route '$domain' to the Nebula DNS" resolvectl domain "$iface" "~$domain" || return 1
    log_success "Name resolution: '$domain' -> ${lh[*]} via $iface."
    log_info "The lighthouse can only answer for hosts it has seen since it started."

    if (( persist )); then
        _dns_install_resolved_unit "$iface" "$domain" "${lh[@]}"
    elif [[ -t 0 && "${NEBULA_NO_PROMPT:-0}" != 1 ]]; then
        if ui_yesno "Persist DNS" "Install a small systemd unit to reapply this on boot?"; then
            _dns_install_resolved_unit "$iface" "$domain" "${lh[@]}"
        fi
    fi
}

manage_name_resolution() {
    local source; source="$(_dns_config_source)"
    [[ -f "$source" ]] || { log_error "Nebula config not found: $source"; return 1; }
    dns_status || return 1
    local r role
    r="$(readable_nebula_config "$source")" || return 1
    role="$(_dns_role "$r")"
    [[ "$r" != "$source" ]] && rm -f "$r"
    echo
    local choice
    if [[ "$role" == lighthouse ]]; then
        choice="$(ui_menu "Name resolution" "Lighthouse DNS actions" \
            "enable" "Enable serve_dns + firewall UDP/53" \
            "back" "Back")" || return 0
        case "$choice" in
            enable) configure_lighthouse_dns ;;
        esac
    else
        choice="$(ui_menu "Name resolution" "Client DNS actions" \
            "apply" "Apply now (until reboot)" \
            "persist" "Apply now + install boot hook (recommended)" \
            "back" "Back")" || return 0
        case "$choice" in
            apply)   configure_client_dns ;;
            persist) configure_client_dns --persist ;;
        esac
    fi
}

dns_cli() {
    local sub="${1:-status}"; shift || true
    case "$sub" in
        status) dns_status ;;
        setup|enable|configure) manage_name_resolution ;;
        apply) configure_client_dns ;;
        persist) configure_client_dns --persist ;;
        lighthouse) configure_lighthouse_dns ;;
        *) log_error "Unknown 'dns' subcommand: $sub (status|setup|apply|persist|lighthouse)"; return 2 ;;
    esac
}

manage_configuration() {
    dynamic_menu_title=("$MENU_PATH" "Instance Settings")
    dynamic_menu_options=("$(get_icon 'validate')Validate Config" "$(get_icon 'configuration')Edit Config" "$(get_icon 'firewall')Edit Firewall" "$(get_icon 'connectivity')Local relay (am_relay)" "$(get_icon 'connectivity')Name resolution (Nebula DNS)")
    dynamic_menu_functions=("check_nebula_config \"$NEBULA_DIR/config.yml\" \"error\"" "edit_nebula_config" "manage_firewall" "relay_local_tui" "manage_name_resolution")
    dynamic_menu dynamic_menu_title dynamic_menu_options dynamic_menu_functions 1 instance_context_refresh \
        "This instance's config.yml: validate, edit, firewall rules (in/out), relay settings, Nebula DNS."
}
