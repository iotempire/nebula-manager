#!/usr/bin/env bash
# Test: Nebula DNS helpers (lighthouse serve_dns + client resolvectl setup).
set -uo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/helpers.sh"

TEST_LABEL="Nebula DNS"
harness_init
export NEBULA_NO_PROMPT=1

if ! yq_is_v4; then
    echo "SKIP: mikefarah yq v4 is required for the lighthouse DNS test"
    exit 77
fi

# A fake resolvectl so command -v succeeds; elevate() logs the sudo command.
cat > "$SANDBOX/bin/resolvectl" <<'MOCK'
#!/usr/bin/env bash
if [[ "${FAKE_RESOLVE_CONFIG:-0}" == 1 ]]; then
    case "${1:-}" in
        dns)    echo "Link 7 (lo): 10.100.0.1" ;;
        domain) echo "Link 7 (lo): ~theprof.mesh" ;;
    esac
else
    case "${1:-}" in
        dns|domain) echo "Link 7 (lo):" ;;
    esac
fi
MOCK
chmod +x "$SANDBOX/bin/resolvectl"

# --- client helpers ---------------------------------------------------------
CLIENT="$SANDBOX/client"
mkdir -p "$CLIENT"
cat > "$CLIENT/config.yml" <<'YAML'
pki:
  ca: /etc/nebula/ca.crt
  cert: /etc/nebula/client.theprof.mesh.crt
  key: /etc/nebula/client.theprof.mesh.key
lighthouse:
  am_lighthouse: false
  hosts:
    - "10.100.0.1"
static_host_map:
  "10.100.0.1": ["vps.theprof.demo:4545"]
listen:
  port: 0
tun:
  dev: lo
firewall:
  inbound: []
YAML

assert_eq "client role detected" "$(_dns_role "$CLIENT/config.yml")" "client"
assert_eq "lighthouse overlay IP parsed" "$(_dns_lh_ips "$CLIENT/config.yml")" "10.100.0.1"
assert_eq "mesh domain derived from the cert name" "$(_dns_mesh_domain "$CLIENT/config.yml")" "theprof.mesh"

# static_host_map fallback when lighthouse.hosts is absent
STATIC_ONLY="$SANDBOX/static.yml"
cat > "$STATIC_ONLY" <<'YAML'
static_host_map:
  "10.100.0.1": ["vps.theprof.demo:4545"]
lighthouse:
  am_lighthouse: false
YAML
assert_eq "static_host_map fallback for lighthouse IPs" "$(_dns_lh_ips "$STATIC_ONLY")" "10.100.0.1"

# --- client status + setup --------------------------------------------------
out="$(NEBULA_DIR="$CLIENT" dns_status 2>&1)"
assert_contains "status shows the role" "$out" "Role:         client"
assert_contains "status shows the lighthouse" "$out" "Lighthouse:   10.100.0.1"
assert_contains "status shows the DNS suffix" "$out" "Mesh domain:  theprof.mesh"
assert_contains "status flags an unconfigured resolver" "$out" "Resolver DNS: <not configured>"
assert_contains "status flags an unconfigured suffix" "$out" "DNS suffix:   <not configured>"
assert_contains "status shows the boot hook" "$out" "Boot hook:    not installed"

out="$(FAKE_RESOLVE_CONFIG=1 NEBULA_DIR="$CLIENT" dns_status 2>&1)"
assert_contains "status shows configured DNS" "$out" "Resolver DNS: 10.100.0.1"
assert_contains "status shows configured suffix" "$out" "DNS suffix:   ~theprof.mesh"

# A service-owned config (0600 nobody/root) is unreadable for the user: fall
# back to the workspace copy next to the certificate instead of failing.
LOCKED="$SANDBOX/locked"; mkdir -p "$LOCKED"
cp "$CLIENT/config.yml" "$LOCKED/config.yml"; chmod 000 "$LOCKED/config.yml"
: > "$LOCKED/client.theprof.mesh.crt"
WS2="$SANDBOX/ws2"; mkdir -p "$WS2"
cp "$CLIENT/config.yml" "$WS2/client.theprof.mesh.yml"
out="$(NEBULA_NO_PROMPT=1 NEBULA_DIR="$LOCKED" CERT_DIR_OVERRIDE="$WS2" dns_status 2>&1)"; rc=$?
assert_eq "status works with an unreadable live config" "$rc" "0"
assert_contains "status says it used the workspace copy" "$out" "workspace copy - the live file is service-owned"
assert_contains "status still knows the lighthouse" "$out" "Lighthouse:   10.100.0.1"
assert_file "the workspace copy is not deleted" "$WS2/client.theprof.mesh.yml"

# A legacy *global* resolved.conf entry points every lookup at the tunnel.
RESD="$SANDBOX/resolved"; mkdir -p "$RESD/resolved.conf.d"
printf '[Resolve]\nDNS=10.100.0.1\nDomains=~theprof.mesh\n' > "$RESD/resolved.conf.d/nebula.conf"
out="$(NEBULA_RESOLVED_DIR="$RESD" NEBULA_DIR="$CLIENT" dns_status 2>&1)"
assert_contains "status flags a legacy global DNS entry" "$out" "Global DNS:   10.100.0.1 in $RESD/resolved.conf.d/nebula.conf"
assert_contains "the global warning explains the downside" "$out" "prefer per-link DNS"
out="$(NEBULA_RESOLVED_DIR="$SANDBOX/empty-resolved" NEBULA_DIR="$CLIENT" dns_status 2>&1)"
assert_not_contains "no global warning without a drop-in" "$out" "Global DNS:"

: > "$SUDO_LOG"
out="$(NEBULA_DIR="$CLIENT" configure_client_dns 2>&1)"; rc=$?
assert_eq "client DNS setup succeeds" "$rc" "0"
assert_contains "client DNS points resolvectl at the lighthouse" "$(cat "$SUDO_LOG")" "resolvectl dns lo 10.100.0.1"
assert_contains "client DNS routes the mesh suffix" "$(cat "$SUDO_LOG")" "resolvectl domain lo ~theprof.mesh"
assert_contains "client DNS reports success" "$out" "Name resolution: 'theprof.mesh'"

# apply + persist installs the boot hook through the elevate path
: > "$SUDO_LOG"
out="$(NEBULA_NO_PROMPT=1 NEBULA_DIR="$CLIENT" configure_client_dns --persist 2>&1)"; rc=$?
assert_eq "client DNS persist succeeds" "$rc" "0"
assert_contains "persist installs the resolver unit" "$(cat "$SUDO_LOG")" "nebula-manager-resolved.service"
assert_contains "persist enables the resolver unit" "$(cat "$SUDO_LOG")" "systemctl enable --now"
assert_contains "the unit is installed world-readable" "$(cat "$SUDO_LOG")" \
    "chmod 0644 /etc/systemd/system/nebula-manager-resolved.service"

# The hook must follow nebula.service through its whole lifecycle: a restart
# creates a new tun device, and the per-link resolvectl settings die with the
# old one. BindsTo/PartOf stop+start it, WantedBy starts it with the service,
# and the readiness loop waits for the device instead of a fixed sleep.
unit_body="$(_dns_resolved_unit_body lo theprof.mesh /usr/bin/resolvectl nebula.service 10.100.0.1)"
assert_contains "the boot hook is ordered after the service" "$unit_body" "After=nebula.service"
assert_contains "the boot hook is bound to the service" "$unit_body" "BindsTo=nebula.service"
assert_contains "the boot hook is restarted with the service" "$unit_body" "PartOf=nebula.service"
assert_contains "the boot hook is pulled in by the service" "$unit_body" "WantedBy=nebula.service"
assert_contains "the boot hook waits for the tun device" "$unit_body" "link show lo"
assert_contains "the readiness loop is bounded" "$unit_body" "sleep 0.5"
assert_not_contains "no fixed sleep hack" "$unit_body" "ExecStartPre"
assert_contains "the boot hook reapplies the DNS server" "$unit_body" "resolvectl dns lo 10.100.0.1"
assert_contains "the boot hook reapplies the mesh suffix" "$unit_body" "resolvectl domain lo ~theprof.mesh"

# The binding is dynamic: an instance unit (nebula@mesh.service) is honoured.
unit_body2="$(_dns_resolved_unit_body lo theprof.mesh /usr/bin/resolvectl 'nebula@mesh.service' 10.100.0.1)"
assert_contains "instance units are bound" "$unit_body2" "BindsTo=nebula@mesh.service"
assert_contains "instance units pull the hook in" "$unit_body2" "WantedBy=nebula@mesh.service"
assert_not_contains "no multi-user.target install key" "$unit_body2" "WantedBy=multi-user.target"

# A value that could break out of the sh -c line is refused before writing.
out="$(NEBULA_NO_PROMPT=1 _dns_install_resolved_unit 'bad iface' theprof.mesh 10.100.0.1 2>&1)"; rc=$?
assert_ne "an unsafe interface name is refused" "$rc" "0"
assert_contains "the refusal explains itself" "$out" "Refusing to build the DNS unit"

# --- the interactive action menu actually reaches the action -----------------
: > "$SUDO_LOG"
out="$(printf '2\n' | NEBULA_DIR="$CLIENT" manage_name_resolution 2>&1)"; rc=$?
assert_eq "name-resolution menu returns success" "$rc" "0"
assert_contains "name-resolution menu reaches the action list" "$out" "Client DNS actions"
assert_contains "name-resolution menu offers the boot hook" "$out" "install boot hook"
assert_contains "menu option 2 applies and persists" "$(cat "$SUDO_LOG")" "systemctl enable --now"

# --- lighthouse setup -------------------------------------------------------
LH="$SANDBOX/lh"
mkdir -p "$LH"
cat > "$LH/config.yml" <<'YAML'
pki:
  ca: /etc/nebula/ca.crt
  cert: /etc/nebula/vps.theprof.mesh.crt
  key: /etc/nebula/vps.theprof.mesh.key
lighthouse:
  am_lighthouse: true
  hosts: []
listen:
  port: 4545
tun:
  dev: lo
firewall:
  inbound: []
YAML

assert_eq "lighthouse role detected" "$(_dns_role "$LH/config.yml")" "lighthouse"
: > "$SUDO_LOG"
out="$(NEBULA_DIR="$LH" configure_lighthouse_dns 2>&1)"; rc=$?
assert_eq "lighthouse DNS setup succeeds" "$rc" "0"
cfg="$(cat "$LH/config.yml")"
assert_contains "serve_dns enabled" "$cfg" "serve_dns: true"
assert_contains "DNS binds the overlay IP" "$cfg" "host: 127.0.0.1"
assert_contains "DNS port set to 53" "$cfg" "port: 53"
assert_contains "firewall allows UDP" "$cfg" "proto: udp"
assert_contains "lighthouse setup reports success" "$out" "Lighthouse DNS enabled"
assert_eq "user-owned lighthouse config used no sudo" "$(sudo_count)" "0"

out="$(printf '1\n' | NEBULA_DIR="$LH" manage_name_resolution 2>&1)"; rc=$?
assert_eq "lighthouse DNS menu returns success" "$rc" "0"
assert_contains "lighthouse menu reaches the action list" "$out" "Lighthouse DNS actions"
assert_contains "lighthouse menu offers serve_dns" "$out" "Enable serve_dns"

out="$(NEBULA_DIR="$LH" dns_status 2>&1)"
assert_contains "status reports serve_dns" "$out" "serve_dns:    enabled"

# --- dns CLI ----------------------------------------------------------------
out="$(NEBULA_DIR="$CLIENT" dns_cli status 2>&1)"
assert_contains "dns status subcommand works" "$out" "Role:         client"

harness_summary
