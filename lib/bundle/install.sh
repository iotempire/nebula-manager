#!/usr/bin/env bash
# Nebula client bundle installer (Linux / macOS)
# ==============================================
# Installs the certificate, private key, CA and config that sit next to this
# script. Existing files are backed up first. If config.yml already exists the
# script shows a diff and asks before overwriting it.
#
# Usage:
#   sudo bash install.sh [--dir /etc/nebula] [--service nebula.service]
#                        [--yes] [--no-start]
#
# User-owned target (no sudo needed):
#   bash install.sh --dir ~/nebula --no-start
#
# Non-interactive: --yes (or NEBULA_INSTALL_YES=1). Never pipe this script into
# bash: it needs its own directory and (for the confirmation) a terminal.
set -uo pipefail

BUNDLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"
DIR="/etc/nebula"
SERVICE=""
ASSUME_YES="${NEBULA_INSTALL_YES:-0}"
NO_START=0
CERTS_ONLY=0
NO_DNS=0
NO_UNIT=0
INSTALL_NEBULA="${NEBULA_INSTALL_NEBULA:-0}"
NEBULA_UNIT_DIR="${NEBULA_UNIT_DIR:-/etc/systemd/system}"

say()  { printf '[install] %s\n' "$*"; }
warn() { printf '[install] WARNING: %s\n' "$*" >&2; }
die()  { printf '[install] ERROR: %s\n' "$*" >&2; exit 1; }

# --- version helpers --------------------------------------------------------
nebula_version_of() {
    local v=""
    v="$("$1" --version 2>/dev/null)" || v="$("$1" -version 2>/dev/null)" || true
    printf '%s\n' "$v" | sed -n 's/.*Version: *//p' | head -n1 | tr -d '[:space:]'
}

version_at_least() {  # $1 = have, $2 = want
    [[ -n "$1" ]] || return 1
    [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" == "$2" ]]
}

nebula_release_arch() {
    case "$(uname -m 2>/dev/null)" in
        x86_64|amd64)  printf 'amd64' ;;
        aarch64|arm64) printf 'arm64' ;;
        armv7l|armv6l) printf 'arm' ;;
        *)             printf '' ;;
    esac
}

# Download and install Nebula from the official release (needs working DNS).
install_nebula_binary() {
    local arch; arch="$(nebula_release_arch)"
    if [[ -z "$arch" ]]; then
        warn "unsupported architecture ($(uname -m 2>/dev/null)); install Nebula manually"
        return 1
    fi
    local url="https://github.com/slackhq/nebula/releases/latest/download/nebula-linux-$arch.tar.gz"
    local tmp; tmp="$(mktemp -d)"
    say "Downloading $url"
    if ! curl -fsSL "$url" -o "$tmp/nebula.tar.gz"; then
        warn "download failed (check DNS/network, or install Nebula manually)"
        rm -rf "$tmp"; return 1
    fi
    if ! tar -xzf "$tmp/nebula.tar.gz" -C "$tmp" nebula nebula-cert; then
        warn "could not extract the Nebula archive"
        rm -rf "$tmp"; return 1
    fi
    if ! asroot cp "$tmp/nebula" "$tmp/nebula-cert" /usr/local/bin/; then
        warn "could not install the binaries into /usr/local/bin"
        rm -rf "$tmp"; return 1
    fi
    asroot chmod 755 /usr/local/bin/nebula /usr/local/bin/nebula-cert 2>/dev/null || true
    rm -rf "$tmp"
    hash -r 2>/dev/null || true
    NEBULA="/usr/local/bin/nebula"
    NEBULA_VER="$(nebula_version_of "$NEBULA")"
    say "Installed Nebula${NEBULA_VER:+ v$NEBULA_VER} into /usr/local/bin"
    NEED_BINARY=0
    NEED_UPGRADE=0
    if [[ -n "$NEBULA_VER" ]] && ! version_at_least "$NEBULA_VER" "1.10"; then
        NEED_UPGRADE=1
        warn "the installed Nebula (v$NEBULA_VER) is still older than v1.10"
    fi
}

# systemd-resolved present and running? Installing it is not harmless: it can
# repoint /etc/resolv.conf at a stub with no upstream, which breaks all DNS.
resolved_ok() {
    command -v resolvectl >/dev/null 2>&1 || return 1
    if command -v systemctl >/dev/null 2>&1; then
        systemctl is-active --quiet systemd-resolved 2>/dev/null || return 1
    fi
    return 0
}

# Warn when a static_host_map hostname does not resolve: Nebula then logs
# "DNS resolution failed for static_map host" and the tunnel never comes up.
check_lighthouse_hosts() {
    [[ -n "$LIGHTHOUSE_HOSTS" ]] || return 0
    command -v getent >/dev/null 2>&1 || return 0
    local h
    for h in $LIGHTHOUSE_HOSTS; do
        getent hosts "$h" >/dev/null 2>&1 && continue
        RESOLVE_FAILED=1
        warn "cannot resolve the lighthouse hostname '$h'."
        warn "Nebula would log 'DNS resolution failed for static_map host' and never connect."
        warn "  fix the system resolver, or add '<public-ip> $h' to /etc/hosts."
    done
}

# Write a minimal unit with the binary/config paths we actually installed.
write_service_unit() {
    if [[ -z "$NEBULA" ]]; then
        warn "cannot write a service unit without a nebula binary"
        return 1
    fi
    local dest="$NEBULA_UNIT_DIR/$SVC" tmp
    tmp="$(mktemp)"
    {
        printf '[Unit]\n'
        printf 'Description=Nebula overlay networking tool\n'
        printf 'Wants=network-online.target nss-lookup.target time-sync.target\n'
        printf 'After=network-online.target\n\n'
        printf '[Service]\n'
        printf 'Type=simple\n'
        printf 'ExecStart=%s -config %s\n' "$NEBULA" "$CONFIG"
        printf 'ExecReload=/bin/kill -HUP $MAINPID\n'
        printf 'Restart=always\n'
        printf 'RestartSec=5\n'
        printf 'SyslogIdentifier=nebula\n\n'
        printf '[Install]\n'
        printf 'WantedBy=multi-user.target\n'
    } > "$tmp"
    if ! asroot cp "$tmp" "$dest"; then
        rm -f "$tmp"
        warn "could not write $dest"
        return 1
    fi
    rm -f "$tmp"
    asroot chmod 644 "$dest" 2>/dev/null || true
    asroot systemctl daemon-reload || { warn "systemctl daemon-reload failed"; return 1; }
    say "Wrote $dest (ExecStart=$NEBULA -config $CONFIG)"
}

usage() {
    cat <<'EOF'
Usage: sudo bash install.sh [options]

Options:
  -d, --dir DIR        Install into DIR (default: /etc/nebula)
  -s, --service NAME   systemd unit / launchd label (default: nebula.service)
  -y, --yes            Do not ask before overwriting an existing config.yml
      --certs-only     Install/refresh only cert/key/CA; keep any config.yml
      --no-start       Install files only; do not (re)start the service
      --no-dns         Do not configure systemd-resolved (mesh DNS)
      --no-unit        Do not write a systemd unit when none exists
      --install-nebula Install/upgrade Nebula (v1.10+) from the official release
  -h, --help           This help

The archive contains a private key: transfer it over a trusted channel and
delete it from the client after installation.
EOF
}

while (( $# )); do
    case "$1" in
        -d|--dir)       [[ $# -ge 2 ]] || die "--dir needs a value"; DIR="$2"; shift 2 ;;
        --dir=*)        DIR="${1#*=}"; shift ;;
        -s|--service)   [[ $# -ge 2 ]] || die "--service needs a value"; SERVICE="$2"; shift 2 ;;
        --service=*)    SERVICE="${1#*=}"; shift ;;
        -y|--yes)       ASSUME_YES=1; shift ;;
        --certs-only)   CERTS_ONLY=1; shift ;;
        --no-start)     NO_START=1; shift ;;
        --no-dns)       NO_DNS=1; shift ;;
        --no-unit)      NO_UNIT=1; shift ;;
        --install-nebula) INSTALL_NEBULA=1; shift ;;
        -h|--help)      usage; exit 0 ;;
        *)              warn "Unknown option: $1"; usage >&2; exit 2 ;;
    esac
done

DIR="${DIR/#\~/$HOME}"
[[ -n "$DIR" ]] || die "Empty install directory"
SVC="$(basename "${SERVICE:-nebula.service}")"

# --- elevation policy -------------------------------------------------------
# Use sudo only when the target really is not writable by us (or when we are
# not root). This keeps user-owned directories (and tests) sudo-free.
SUDO=""
if [[ "$(id -u)" -ne 0 ]]; then
    writable=0
    if [[ -d "$DIR" ]]; then
        [[ -w "$DIR" ]] && writable=1
    else
        parent="$(dirname "$DIR")"
        [[ -d "$parent" && -w "$parent" ]] && writable=1
    fi
    if (( ! writable )); then
        command -v sudo >/dev/null 2>&1 \
            || die "root is required for $DIR and sudo is not installed"
        SUDO="sudo"
    fi
fi

# If the unit runs as an unprivileged user, the files must be owned by that
# user: the private key is mode 600 and otherwise unreadable for the service.
SERVICE_USER=""
if [[ -n "$SUDO" ]] && command -v systemctl >/dev/null 2>&1; then
    SERVICE_USER="$(systemctl show -p User --value "$SVC" 2>/dev/null || true)"
    [[ "$SERVICE_USER" == "root" ]] && SERVICE_USER=""
fi
asroot() { if [[ -n "$SUDO" ]]; then sudo "$@"; else "$@"; fi; }

# --- locate the bundle files ------------------------------------------------
shopt -s nullglob
CA="$BUNDLE_DIR/ca.crt"
[[ -f "$CA" ]] || die "ca.crt not found in $BUNDLE_DIR"

CERT="" KEY="" NAME=""
for f in "$BUNDLE_DIR"/*.crt; do
    base="$(basename "$f")"
    [[ "$base" == "ca.crt" ]] && continue
    n="${base%.crt}"
    if [[ -f "$BUNDLE_DIR/$n.key" ]]; then
        CERT="$f"; KEY="$BUNDLE_DIR/$n.key"; NAME="$n"; break
    fi
done
[[ -n "$CERT" ]] || die "no <name>.crt + <name>.key pair found in $BUNDLE_DIR"

TMPL=""
for c in "$BUNDLE_DIR/config.yml" "$BUNDLE_DIR/config.yml.template"; do
    [[ -f "$c" ]] && { TMPL="$c"; break; }
done
[[ -n "$TMPL" ]] || die "config.yml not found in $BUNDLE_DIR"

# --- bundle metadata (mesh DNS + lighthouse hostnames) ----------------------
BUNDLE_DNS_FILE="$BUNDLE_DIR/nebula-dns.conf"
TUN=""; DOMAIN=""; LIGHTHOUSES=""; LIGHTHOUSE_HOSTS=""
if [[ -f "$BUNDLE_DNS_FILE" ]]; then
    while IFS='=' read -r _k _v; do
        _v="${_v%\"}"; _v="${_v#\"}"
        case "$_k" in
            TUN)              TUN="$_v" ;;
            DOMAIN)           DOMAIN="$_v" ;;
            LIGHTHOUSES)      LIGHTHOUSES="$_v" ;;
            LIGHTHOUSE_HOSTS) LIGHTHOUSE_HOSTS="$_v" ;;
        esac
    done < "$BUNDLE_DNS_FILE"
fi

# --- render the config for the chosen directory -----------------------------
RENDERED="$(mktemp)" || die "cannot create a temporary file"
CLEANUP_FILES=("$RENDERED")
cleanup() { rm -f "${CLEANUP_FILES[@]}"; }
trap cleanup EXIT
if [[ "$DIR" == "/etc/nebula" ]]; then
    # The template already points at the default directory: nothing to rewrite.
    cp "$TMPL" "$RENDERED" || { rm -f "$RENDERED"; die "cannot render $TMPL"; }
else
    # Substitute while consuming the line, so the loop always terminates - even
    # when the new path contains the old one. (Replacing in place spun forever
    # when old == new, which stalled every default /etc/nebula install.)
    awk -v old="/etc/nebula" -v new="$DIR" '{
        out = ""
        while ((i = index($0, old)) > 0) {
            out = out substr($0, 1, i-1) new
            $0 = substr($0, i+length(old))
        }
        print out $0
    }' "$TMPL" > "$RENDERED" || { rm -f "$RENDERED"; die "cannot render $TMPL"; }
fi

CONFIG="$DIR/config.yml"

# --- existing config: show a diff and ask -----------------------------------
if [[ "$CERTS_ONLY" != "1" && -f "$CONFIG" ]]; then
    say "config.yml already exists: $CONFIG"
    say "Proposed changes (- existing, + bundle):"
    CURRENT="$CONFIG"
    if [[ ! -r "$CONFIG" ]]; then
        # Service-owned configs are often unreadable; show the diff through the
        # same privilege path used for the write.
        TMPCUR="$(mktemp)"
        CLEANUP_FILES+=("$TMPCUR")
        if asroot cat "$CONFIG" > "$TMPCUR" 2>/dev/null; then
            CURRENT="$TMPCUR"
        else
            warn "cannot read $CONFIG; showing the proposed file instead"
            CURRENT="/dev/null"
        fi
    fi
    if command -v diff >/dev/null 2>&1; then
        diff -u "$CURRENT" "$RENDERED" || true
    else
        warn "diff is not available; showing the proposed file instead"
        cat "$RENDERED"
    fi
    if [[ "$ASSUME_YES" != "1" ]]; then
        if [[ ! -t 0 ]]; then
            warn "refusing to overwrite config.yml without a terminal or --yes"
            rm -f "$RENDERED"
            exit 1
        fi
        printf 'Overwrite the existing config? [y/N] '
        read -r answer || answer=""
        case "$answer" in
            y|Y|yes|YES) ;;
            *) say "aborted - nothing was changed"
               say "Tip: --certs-only refreshes cert/key/CA without touching config.yml"
               rm -f "$RENDERED"; exit 1 ;;
        esac
    fi
fi

# --- install ----------------------------------------------------------------
asroot mkdir -p "$DIR" || { rm -f "$RENDERED"; die "cannot create $DIR"; }
STAMP="$(date +%Y%m%d-%H%M%S)"
backup() { [[ -f "$1" ]] && asroot cp -p "$1" "$1.bak.$STAMP" || true; }

if [[ "$CERTS_ONLY" != "1" ]]; then backup "$CONFIG"; fi
backup "$DIR/$NAME.crt"
backup "$DIR/$NAME.key"
backup "$DIR/ca.crt"

# Keep the ownership of an existing installation when the unit names no user
# (service-owned /etc/nebula directories often belong to a dedicated uid).
if [[ -z "$SERVICE_USER" && -n "$SUDO" && -e "$DIR/$NAME.crt" ]]; then
    SERVICE_USER="$(ls -nd "$DIR/$NAME.crt" 2>/dev/null | awk '{ print $3":"$4 }')"
fi

asroot cp "$CERT" "$DIR/$NAME.crt" || { rm -f "$RENDERED"; die "failed to install $NAME.crt"; }
asroot cp "$KEY"  "$DIR/$NAME.key"  || { rm -f "$RENDERED"; die "failed to install $NAME.key"; }
asroot cp "$CA"   "$DIR/ca.crt"     || { rm -f "$RENDERED"; die "failed to install ca.crt"; }
asroot chmod 644 "$DIR/$NAME.crt" "$DIR/ca.crt" 2>/dev/null || true
asroot chmod 600 "$DIR/$NAME.key" 2>/dev/null || true
if [[ -n "$SERVICE_USER" ]]; then
    asroot chown "$SERVICE_USER" "$DIR/$NAME.crt" "$DIR/$NAME.key" "$DIR/ca.crt" 2>/dev/null \
        || warn "could not hand the installed files to '$SERVICE_USER'"
fi
if [[ "$CERTS_ONLY" == "1" ]]; then
    if [[ -f "$CONFIG" ]]; then
        say "Kept the existing config.yml (--certs-only)"
    else
        warn "--certs-only: no config.yml installed (none existed)"
    fi
else
    asroot cp "$RENDERED" "$CONFIG" || { rm -f "$RENDERED"; die "failed to install config.yml"; }
    asroot chmod 644 "$CONFIG" 2>/dev/null || true
    [[ -n "$SERVICE_USER" ]] && asroot chown "$SERVICE_USER" "$CONFIG" 2>/dev/null || true
fi
rm -f "$RENDERED"

say "Installed '$NAME' into $DIR"
if [[ "$CERTS_ONLY" == "1" ]]; then
    say "  $NAME.crt, $NAME.key, ca.crt"
else
    say "  $NAME.crt, $NAME.key, ca.crt, config.yml"
fi

# --- validation ---------------------------------------------------------------
NEED_BINARY=0
NEED_UPGRADE=0
RESOLVE_FAILED=0
NEBULA=""
if command -v nebula >/dev/null 2>&1; then
    NEBULA="$(command -v nebula)"
elif [[ -x "$DIR/nebula" ]]; then
    NEBULA="$DIR/nebula"
else
    NEED_BINARY=1
fi
NEBULA_VER=""
if [[ -n "$NEBULA" ]]; then
    NEBULA_VER="$(nebula_version_of "$NEBULA")"
    if [[ -n "$NEBULA_VER" ]] && ! version_at_least "$NEBULA_VER" "1.10"; then
        NEED_UPGRADE=1
        warn "nebula v$NEBULA_VER is older than v1.10: it cannot read V2 certificates."
    fi
fi

# Offer to fix a missing or too-old binary: the bundled certificates are V2.
if (( NEED_BINARY || NEED_UPGRADE )); then
    if [[ "$INSTALL_NEBULA" == "1" ]]; then
        install_nebula_binary || true
    elif [[ -t 0 ]]; then
        printf '[install] Install/upgrade Nebula (v1.10+) from the official release now? [y/N] '
        read -r _ans || _ans=""
        case "$_ans" in [yY]*) install_nebula_binary || true ;; esac
    fi
fi

if [[ -n "$NEBULA" ]]; then
    if [[ -f "$CONFIG" ]]; then
        # A root-owned 600 key cannot be read as the invoking user; validate
        # with the same privilege used to install the files.
        VAL_CMD=( "$NEBULA" )
        if [[ -n "$SUDO" ]] && { [[ ! -r "$CONFIG" ]] || [[ ! -r "$DIR/$NAME.key" ]]; }; then
            VAL_CMD=( asroot "$NEBULA" )
        fi
        VAL_OUT="$(mktemp)"; CLEANUP_FILES+=("$VAL_OUT")
        if "${VAL_CMD[@]}" -test -config "$CONFIG" >"$VAL_OUT" 2>&1; then
            cat "$VAL_OUT"
            say "Configuration validated with nebula -test"
        else
            cat "$VAL_OUT" >&2
            warn "nebula -test reported a problem; check $CONFIG before starting the service"
            if grep -q 'proper nebula certificate banner' "$VAL_OUT" 2>/dev/null; then
                NEED_UPGRADE=1
                warn "This 'nebula' cannot read the bundle's V2 certificate (v1.10+ needed)."
            fi
        fi
    else
        say "No config.yml present; skipped validation"
    fi
else
    say "nebula binary not found in PATH; skipped config validation"
fi

check_lighthouse_hosts

# --- guidance when Nebula itself is not set up ------------------------------
NEED_UNIT=0
START_FAILED=0
: "${NEED_BINARY:=0}"
: "${NEED_UPGRADE:=0}"
print_next_steps() {
    (( NEED_BINARY || NEED_UNIT || NEED_UPGRADE || RESOLVE_FAILED )) || return 0
    local os; os="$(uname -s 2>/dev/null || echo unknown)"
    printf '\n'
    say "Next steps - Nebula is not fully set up on this host yet:"
    if (( NEED_BINARY || NEED_UPGRADE )); then
        local arch; arch="$(nebula_release_arch)"
        if [[ "$os" == "Darwin" ]]; then
            if (( NEED_UPGRADE )); then
                say "  * Upgrade Nebula to v1.10+ (V2 certificates):  brew upgrade nebula"
            else
                say "  * Install Nebula (v1.10+ for V2 certificates):  brew install nebula"
            fi
        elif [[ -n "$arch" ]]; then
            if (( NEED_UPGRADE )); then
                say "  * Upgrade Nebula to v1.10+ (V2 certificates need it):"
            else
                say "  * Install Nebula (v1.10+ is required for V2 certificates):"
            fi
            say "      curl -fsSL https://github.com/slackhq/nebula/releases/latest/download/nebula-linux-$arch.tar.gz \\"
            say "        | sudo tar -xz -C /usr/local/bin nebula nebula-cert"
            say "      Distribution packages are often older (Debian 12: 1.6.1, Debian 13: 1.9.3)."
        else
            say "  * Install/upgrade Nebula to v1.10+: https://github.com/slackhq/nebula/releases"
        fi
    fi
    if (( NEED_UNIT )) && [[ "$os" != "Darwin" ]]; then
        say "  * Install the service unit and start it:"
        say "      sudo curl -fsSL https://raw.githubusercontent.com/slackhq/nebula/master/examples/service_scripts/nebula.service \\"
        say "        -o /etc/systemd/system/${SVC:-nebula.service}"
        say "      sudo systemctl daemon-reload && sudo systemctl enable --now ${SVC:-nebula.service}"
    fi
    if (( RESOLVE_FAILED )); then
        say "  * The lighthouse hostname does not resolve, so the tunnel cannot come up:"
        say "      repair DNS, or add \"<public-ip> $LIGHTHOUSE_HOSTS\" to /etc/hosts."
    fi
    say "  Certificates and config are already in $DIR."
}

# --- optional mesh DNS (systemd-resolved) -----------------------------------
# The bundle carries nebula-dns.conf when the mesh suffix and the lighthouse
# overlay IPs were known at export time.
install_resolved_hook() {
    local iface="$1" domain="$2"; shift 2
    local -a ips=("$@")
    local rc; rc="$(command -v resolvectl)" || return 0
    # Never interpolate unvalidated values into the unit's `sh -c` line.
    local v ip_bin
    ip_bin="$(command -v ip 2>/dev/null || echo /sbin/ip)"
    for v in "$iface" "$domain" "$SVC" "$rc" "$ip_bin" "${ips[@]}"; do
        [[ "$v" =~ ^[A-Za-z0-9._:@/-]+$ ]] || { warn "unsafe value in the DNS unit: '$v'"; return 1; }
    done
    local tmp; tmp="$(mktemp)"
    {
        printf '[Unit]\n'
        printf 'Description=Apply Nebula DNS settings to systemd-resolved\n'
        printf 'After=%s\n' "$SVC"
        printf 'BindsTo=%s\n' "$SVC"
        printf 'PartOf=%s\n\n' "$SVC"
        printf '[Service]\n'
        printf 'Type=oneshot\n'
        printf 'RemainAfterExit=yes\n'
        # nebula.service is Type=simple: it returns before the tun device exists.
        printf "ExecStart=/bin/sh -c 'i=0; while [ \$i -lt 10 ]; do %s link show %s >/dev/null 2>&1 && break; i=\$((i+1)); sleep 0.5; done; %s dns %s %s && %s domain %s ~%s'\n\n" \
            "$ip_bin" "$iface" "$rc" "$iface" "${ips[*]}" "$rc" "$iface" "$domain"
        printf '[Install]\n'
        printf 'WantedBy=%s\n' "$SVC"
    } > "$tmp"
    local dest="/etc/systemd/system/nebula-manager-resolved.service"
    if asroot cp "$tmp" "$dest"; then
        # mktemp is 0600; systemd warns about world-inaccessible unit files.
        asroot chmod 644 "$dest" || warn "could not chmod 644 $dest"
        asroot systemctl daemon-reload >/dev/null 2>&1 || true
        # Drop links from an older version (WantedBy=multi-user.target).
        asroot systemctl disable nebula-manager-resolved.service >/dev/null 2>&1 || true
        if asroot systemctl enable --now nebula-manager-resolved.service >/dev/null 2>&1; then
            say "Installed $dest (runs with $SVC: on start and on every restart)"
        else
            warn "could not enable nebula-manager-resolved.service"
        fi
    else
        warn "could not install $dest"
    fi
    rm -f "$tmp"
}

apply_bundle_dns() {
    [[ -f "$BUNDLE_DNS_FILE" ]] || return 0
    [[ "$(uname -s 2>/dev/null)" == "Linux" ]] || return 0
    [[ -n "$DOMAIN" && -n "$LIGHTHOUSES" ]] || return 0
    local -a ips=()
    read -r -a ips <<< "$LIGHTHOUSES"
    (( ${#ips[@]} )) || return 0
    local iface="${TUN:-nebula1}"
    if ! resolved_ok; then
        warn "systemd-resolved is not available or not running; mesh DNS not configured."
        warn "  * safest on servers: add the mesh hostnames to /etc/hosts"
        warn "  * or install/configure systemd-resolved (see docs/dns.md) and re-run"
        warn "  * or point your resolver at ${ips[0]} for ~$DOMAIN"
        return 0
    fi
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        ip link show "$iface" >/dev/null 2>&1 && break
        sleep 1
    done
    if ! asroot resolvectl dns "$iface" "${ips[@]}"; then
        warn "could not point $iface at ${ips[*]}; set it manually"
        return 0
    fi
    asroot resolvectl domain "$iface" "~$DOMAIN" || warn "could not route ~$DOMAIN to $iface"
    say "Mesh DNS: ~$DOMAIN -> ${ips[*]} via $iface"
    say "The lighthouse only answers for hosts it has seen since it started."
    if [[ -n "$SUDO" ]] || [[ "$(id -u)" -eq 0 ]]; then
        install_resolved_hook "$iface" "$DOMAIN" "${ips[@]}"
    else
        say "Skipped the boot hook (user-owned install); reapply after reboot."
    fi
}

# --- service ----------------------------------------------------------------
if [[ "$NO_START" == "1" ]]; then
    say "Service start skipped (--no-start)"
    if [[ "$NO_DNS" != "1" && -f "$BUNDLE_DIR/nebula-dns.conf" ]]; then
        say "Mesh DNS not applied (the service was not started); re-run without --no-start."
    fi
    print_next_steps
    say "Done. Start Nebula manually or with your service manager."
    exit 0
fi

OS="$(uname -s 2>/dev/null || echo unknown)"
if [[ "$OS" == "Darwin" ]]; then
    if command -v brew >/dev/null 2>&1 && brew services list 2>/dev/null | awk 'NR>1 { print $1 }' | grep -qx nebula; then
        if brew services restart nebula; then
            say "Restarted nebula via 'brew services'"
        else
            warn "could not restart nebula via 'brew services'"
        fi
    else
        LABEL="$SERVICE"
        if [[ -z "$LABEL" ]]; then
            for p in "$HOME/Library/LaunchAgents"/*nebula*.plist \
                     /Library/LaunchDaemons/*nebula*.plist \
                     /Library/LaunchAgents/*nebula*.plist; do
                [[ -f "$p" ]] && { LABEL="$(basename "$p" .plist)"; break; }
            done
        fi
        if [[ -n "$LABEL" ]]; then
            if launchctl print "system/$LABEL" >/dev/null 2>&1; then
                if asroot launchctl kickstart -k "system/$LABEL"; then
                    say "Restarted launchd service $LABEL"
                else
                    warn "could not restart launchd service $LABEL"
                fi
            elif launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
                if launchctl kickstart -k "gui/$(id -u)/$LABEL"; then
                    say "Restarted launchd service $LABEL"
                else
                    warn "could not restart launchd service $LABEL"
                fi
            else
                warn "launchd label '$LABEL' is not loaded; start Nebula manually"
            fi
        else
            warn "no Nebula launchd/brew service found; start Nebula manually"
        fi
    fi
elif command -v systemctl >/dev/null 2>&1; then
    SVC="${SERVICE:-nebula.service}"
    SVC="$(basename "$SVC")"
    if systemctl cat "$SVC" >/dev/null 2>&1; then
        asroot systemctl enable "$SVC" >/dev/null 2>&1 || true
        if asroot systemctl restart "$SVC"; then
            say "Restarted $SVC"
        elif asroot systemctl start "$SVC"; then
            say "Started $SVC"
        else
            warn "could not start $SVC; run 'systemctl status $SVC' for details"
            asroot journalctl -xeu "$SVC" --no-pager -n 12 2>/dev/null | sed 's/^/    /' || true
            START_FAILED=1
        fi
    elif [[ "$NO_UNIT" != "1" ]] && write_service_unit; then
        if asroot systemctl enable --now "$SVC"; then
            say "Enabled and started $SVC"
        else
            warn "could not start $SVC after writing the unit"
            asroot journalctl -xeu "$SVC" --no-pager -n 12 2>/dev/null | sed 's/^/    /' || true
            START_FAILED=1
        fi
    else
        warn "systemd unit '$SVC' not found; install Nebula's service unit first"
        warn "files are installed - start Nebula manually once the unit exists"
        NEED_UNIT=1
    fi
else
    warn "no systemd/launchd detected; start Nebula manually"
fi

if [[ "$NO_DNS" == "1" ]]; then
    say "Mesh DNS setup skipped (--no-dns)"
elif (( START_FAILED )); then
    say "Mesh DNS not applied (the service did not start)."
else
    apply_bundle_dns
fi
print_next_steps
