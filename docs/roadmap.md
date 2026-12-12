# Roadmap & TODO

[← Back to README](../README.md) · [Documentation map](../README.md#documentation-map)

---

Status of implemented features and the work that is still open. Items marked
for manual confirmation need a real Windows/macOS/Android/iOS host.

## Status

- [x] **`import` wizard** – detect a running Nebula (service, binaries, config,
      certs, `tun.dev`, `listen.port`, lighthouse role) and generate
      `nebula-manager.conf`; never silently elevate (show reason + command).
- [x] **`instance add/list/remove/enable/disable`** (`server` alias) – manage
      `[server.*]` entries (idempotent add, informational `role`/`host`).
- [x] **`import --bundle` client setup** – install a bundle + service on a new host
      (the former `client-setup` idea).
- [ ] **`profile create`** – group collections for a class: issue certs with
      `--groups <group>` and a `--subnets`/`local_cidr` scope, render one config
      per member (lighthouse + group isolation), and emit per-member
      self-contained bundles, the shared `ca.crt`, install scripts and a **per-OS
      README** (Linux/macOS + a Windows PowerShell snippet). Target output is a
      ready-to-hand-out `dist/<group>/` directory; `fleet serve` can then hand it
      out.
- [ ] **`verify`** – re-check reachability to the lighthouse (and the certificate
      chain) from a client, so a student can confirm their install without the
      teacher's console.
- [x] **Mobile certificates** – `sign --in-pub KEY.pub` signs a device-generated
      public key (no `.key` written) and `--qr OUT.png` emits the QR scanned by
      **Mobile Nebula** (Android/iOS); also available in the TUI with the
      “Is this certificate for a phone/tablet?” prompt.
- [x] **Batch group editing** – selector + add/remove/move/set/rename/prune.
- [x] **Firewall policy packs** – group-targeted packs embedded in bundles,
      applied locally, or exported per host for an existing fleet.
- [x] **Batch node firewalls** – `cert firewall --from-group …` rewrites the
      stored per-node configs (lighthouse-safe, auto policy pack, remembered).
- [x] **Relays** – `relay:` block support end to end: stored per-node setting
      (`cert relay --relay/--no-relay/--am-relay/--show`, `--rebundle`), emitted
      by node-config rendering and bundles, `sign --relay`, `fleet ssh
      --relay/--no-relay`, `relay local --am-relay/--show` on this host
      (backup + `nebula -test` + restart + auto-restore), relay state in `diag`
      and `firewall explain` with unknown/expired-address warnings →
      [relay.md](relay.md).
- [ ] **Firewall editor multi-group semantics** – the per-host rule editor still
      writes `groups: [a,b]` when several groups are picked. Nebula AND-s that
      list, so “allow from any of these groups” must emit one `group:` rule per
      selection (as the batch path now does).
- [x] **Certificate-store history** – action log, datestamped backups, optional
      git snapshots (private keys always excluded).
- [x] **Remote fleet push** – `fleet ssh` fetches the remote config, merges a
      policy/firewall locally, shows a diff, uploads with a timestamped backup,
      validates and restarts. `fleet bundle` renders the archives, `fleet serve`
      publishes them over HTTP (read-only, copyparty password, python fallback)
      and `fleet croc` shares them one receiver at a time with croc's own code.
- [x] **Mesh DNS follows the service lifecycle** –
      `nebula-manager-resolved.service` is bound to the Nebula unit
      (`After`/`BindsTo`/`PartOf`, `WantedBy=<unit>`), waits for the tun device
      on start (instead of a fixed `sleep 2`), is installed `0644` with
      `daemon-reload` + `enable --now`, and `fleet ssh`/`fleet update`/`relay
      local` nudge it after a restart for hosts that still carry the old unit
      (a new tun device drops the per-link DNS settings). See
      [ADR-19](decisions.md) and [dns.md](dns.md).
- [x] **Serial SSH updates** – `fleet update --select …` pushes the same
      firewall/relay/config change to every selected node, one host after the
      other, with a result table. `--short` uses the first label of the
      certificate name, `--host` forces one host. Authentication is automatic:
      at a terminal (and `NEBULA_NO_PROMPT` unset) keys are tried first, then one
      password login, then a sudo password — asked at most twice, because the
      read and the apply each run in one TTY session (sudo's timestamp is
      per-TTY, so `sudo -v` cannot be shared); scripts/cron stay key-only.
      `--interactive` / `--no-interactive` force either behaviour. TUI:
      *Fleet ▸ Update node(s) over SSH*.
- [x] **Single-file release build** – `make build` (`make release` alias)
      generates `dist/nebula-manager` with modules and runtime assets embedded,
      plus a checksum. The modular `lib/` tree stays canonical; the artifact is
      attached to GitHub Releases and supports a one-`curl` install/update.
- [ ] **Real-network confirmation for fleet** – run `fleet serve` in front of a
      real class (copyparty password, then the python fallback) including the
      router/port-forward and reverse-tunnel variants, `fleet croc` through a
      NAT/eduroam link, and `fleet ssh` against a node with key auth +
      passwordless sudo. **Partially done:** the first classroom-sized croc run
      answered `relay admission rejected` (per-source-IP admission limits), which
      is why the class path is HTTP now and croc is limited to one receiver at a
      time (`--local` for a single lab VLAN).
- [ ] **`fleet serve` niceties** – a QR code for the class URL (so students can
      scan instead of typing it), an optional one-time password note in
      `README.txt`, and `--stop`/`--status` for a copyparty started in the
      background (today it runs in the foreground until Ctrl-C).
- [x] **Linux bundle installer provides the systemd unit.** Field report
      2026-11-17 (Debian, release tarball): `install.sh` now writes
      `/etc/systemd/system/<unit>` with the detected `ExecStart` and the installed
      config path when the package shipped no unit, runs `daemon-reload` and
      `enable --now` (`--no-unit` opts out, `NEBULA_UNIT_DIR` overrides the
      directory). It can also install/upgrade Nebula itself (`--install-nebula`).
- [ ] **`import --bundle` / `fleet ssh` need the same unit check** – both still
      assume a `nebula.service` exists on the target.
- [x] **Never emit `firewall.inbound_action`/`outbound_action: accept`.** Nebula
      only accepts `drop` and `reject`; `node_fw_render_policy permissive` and the
      `permissive` mode now render `drop` (the explicit allow-all rules do the
      rest), and `policy_validate` rejects any other action value. Tests updated.
      `firewall explain` also reports `drop` (not `accept`) when
      `outbound_action` is absent, matching Nebula's default-deny behaviour.
- [x] **Document the lighthouse-outside-the-network warnings.** Explained in
      [operations.md ▸ Field notes](operations.md#-field-notes-debian-clients) and
      [dns.md](dns.md#-debian-enabling-systemd-resolved-can-break-dns): expected
      when the lighthouse is in a different overlay subnet; discovery still works.
- [ ] **Wide default prefix for certificate addresses.** Nebula's `-ip` sets both the node's
      address *and* the network it may talk to, so a mesh split into `/24`s silently breaks every
      cross-range flow: the client hangs, `firewall explain` looks correct, and the cause is
      invisible. `sign` should suggest addresses from a wide prefix (`/16`) rather than a `/24`,
      warn when a new certificate's networks do not cover the other certificates in the same
      workspace, and `docs/certificates.md` should state the `-ip` semantics plainly. Tailscale
      allocates from `100.64.0.0/10` and NetBird defaults to a `/16` for the same reason.
- [ ] **Better menu hierarchy** – revisit the top-level grouping once the fleet
      features land (the current rename to *Instances* / *Instance Settings* /
      *Updates & Install* / *Manager Setup* is the surgical first step). The
      policy work made the real problem visible: *Certificate Management* mixes
      identity, policies and distribution. Target structure (see
      [policy-cookbook.md](policy-cookbook.md#menu-structure--the-current-state-and-a-proposal)):
      - **Certificates** – identity only (list/sign/revoke/expiry, groups,
        workspace, store history).
      - **Policies** – packs, batch firewall for nodes, relay for nodes.
      - **Distribute** – bundle, serve (HTTP), croc, SSH push, probe.
      - **This host** – config edit/validate, local firewall, local relay, DNS,
        service control.
      - Smaller steps that help meanwhile: merge *Connectivity* + *Diagnostics* +
        *Benchmarks* into **Test & Diagnose**; keep the one-line subtitle on every
        menu (already implemented); make every action either headless-documented
        or removed, so the TUI and the CLI never drift apart.
      - **Done already:** policy choices state their rules (`policy explain`,
        `policy list`, pack menu labels, batch preview, bundle log) and
        *Certificates ▸ Policy Packs* exists as the pack library.
- [ ] **Pod/container support** – detect Nebula running under `podman`/`docker` and
      route lifecycle actions through the container runtime instead of `systemctl`.
- [ ] **macOS `launchd` in the TUI** – the bundle's `install.sh` already restarts
      brew/launchd services; the manager's own service menu is still systemd-only.
- [x] **Windows native bundle installer** (`install.ps1`) – elevation, key ACLs and
      `nebula.exe -service install/start` are implemented; a real-host run is
      tracked in the manual checklist below.
- [x] **Network renumbering** – `cert renumber --prefix N` re-signs every non-CA
      certificate with the same address under a new mask (e.g. `/24` → `/16`),
      keeping groups, routed subnets and — with `--keep-keys` — the private keys.
      Dry-run, snapshot and action log included.
- [ ] **Pre-1.10 client compatibility** – optionally create a v1 CA/certificates
      (`nebula-cert ca -version 1`) for meshes that still contain hosts with old
      distribution packages (Debian 12: 1.6.1, Debian 13: 1.9.3). Today those
      hosts get upgrade instructions, and v2 certs fail with `bytes did not
      contain a proper nebula certificate banner`.
- [ ] Optional `nebula-cert` JSON health checks / richer diagnostics output.

### Manual platform confirmation (needed)

These cannot be proven by the Linux test suite (the Windows service/ACL flow is
mock-tested under `pwsh`; the mobile flows need real devices). Check them off
after a first-hand run.

- [ ] **Windows 11 — real host**: unpack a client bundle and run
      `install.ps1` (first `-NoStart -Yes`, then without `-NoStart`). Confirm:
      UAC elevation, key ACL (`SYSTEM` + `Administrators`), config diff + backup,
      `nebula.exe -test`, and `nebula.exe -service install` followed by
      start/restart of the `Nebula` service. Also confirm `-CertsOnly` updates a
      certificate without touching `config.yml`.
- [ ] **Android — real device**: install **Mobile Nebula** from Google Play
      (and confirm whether an F-Droid build is available), sign a device key on
      the CA host with `sign --in-pub KEY.pub --qr OUT.png`, scan the QR, paste
      `ca.crt`, add the lighthouse (`10.100.0.1` / `vps.theprof.demo:4545`),
      enable the site, and confirm `ping` and `*.theprof.mesh` name resolution
      from another node.
- [ ] **iPhone/iOS — real device**: same flow through the App Store version:
      QR/certificate import, `ca.crt`, lighthouse, VPN permission, and a `ping`
      from a desktop node. Confirm the app version and iOS minimum in the notes.

---

## Ideas (not scheduled, no promise)

Collected while building the relay/fleet work. Each is small enough to pick up
independently; promote to a checkbox above when it is actually planned.

**Relays** (see [relay.md](relay.md), ADR-14/15)

- `cert relay --relay` without an address could suggest the lighthouse(s) found
  in the workspace instead of failing.
- A `diag` hint for “this node is relaying everything”: compare the relay list
  with the certs' networks and say so when a segment could connect directly.
- Selector support for relay state (`relay:on`, `relay:off`, `relay:none`) so
  batch commands can target “whoever uses a relay” without `--show` + copy.
- Warn in `cert bundle` when a **peer** bundle has `use_relays` but the relay
  certificate in `relays:` expires before the client certificate.
- `relay local --use-relays off` ships, but a `relay local --status --json`
  would help monitoring/scripts.

**Fleet & distribution**

- **`fleet pack`** – one archive with a folder per node for a class (the only
  shape where “download once, everybody gets it” works; a bundle is bound to one
  certificate).
- QR code for the `fleet serve` URL (`qrencode`-free: render a PNG with the same
  code path as `sign --qr`), plus `--stop`/`--status` for a background server.
- `fleet verify` / `verify`: a client-side check that the install actually joined
  the mesh (lighthouse reachable, certificate chain, mesh DNS), printable for the
  student to paste back.
- `fleet ssh` for a *list* of nodes (loop, per-host result table) – today it is
  one target per invocation.

**Certificates & config**

- `cert list --format json` (the CSV is already pipe-friendly; scripts would
  prefer JSON) and `--relay`/`--expired` filters.
- `profile create` – a class template: issue a cohort with the same groups,
  subnets and relay in one command.
- Node configs: an `--with-relay`-style “preview what the next bundle would ship”
  (today `cert relay --dry-run` covers it for relay changes only).
- Keep a per-node “why” note (e.g. “NATed lab router”) that `cert list` could
  show next to the relay column.

**Plumbing**

- A docs test: every `docs/*.md` linked from the README map, every relative link
  resolves (cheap `grep`/`test -f` loop in `run_tests.sh`).
- Make the single-file build embed `VERSION` and the module list from one place
  (today `MODULES` is duplicated in `build_single.sh` and `nebula-manager`).
- `test_relay.sh` covers the CLI paths; a small fixture-based test for
  `relay_apply_to_config` against the **real** Nebula binary would catch future
  YAML shape regressions (skipped when `nebula` is absent).

---

## Before the Python frame (prep checklist)

Agreed direction: bash stays the **engine and the deployable artefact**; a Python
core (Textual TUI, later a web UI, multi-admin store) grows behind the same CLI
(see the language/architecture discussion, to be recorded as ADR-20). Do these
simplifications **first**, so the Python side has a clean, testable seam.

**P0 — define the seam (≈2½ days)**

- [ ] **`--json` + one `emit` layer for the read-only commands** (`cert list`,
      `status`, `diag`, `cert relay --show`, `policy explain`, `fleet probe`).
      Enables differential tests bash↔Python and is what the web UI will need.
- [ ] **Replace the `SEL_FILES/SEL_NAMES/SEL_IPS/SEL_GROUPS` parallel arrays**
      with one record stream (`cert_select_tsv`, `cert_select_each`), keeping a
      thin `SEL_*` shim during the migration.
- [ ] **Write down the per-node state schema** (`node-relay.tsv`,
      `node-firewall.tsv`, policy packs, `<name>.yml`, `nebula-manager.conf`) as
      one model with accessor functions instead of ad-hoc reads.

**P1 — de-duplicate what already bit us (≈3 days)**

- [ ] **One fleet apply builder**: upload as the user to `/tmp`, then one remote
      script (passed as an argument, never stdin) doing backup → install →
      `nebula -test` → restart → DNS hook; `-tt` only when sudo needs it. Removes
      the base64-argument machinery and the separate staged-read path.
- [ ] **One path-picking helper** (`ui_menu_or_text`, `ui_choose_or_path`,
      `_fleet_ask_config_file`, workspace selector → `ui_pick`).
- [ ] **One menu table per menu** (id/label/subtitle/keywords/handler) instead of
      the array + keyword index in `lib/ui.sh` + dispatch `case` in
      `nebula-manager`.

**P2 — hygiene the Python tests inherit (≈1–2 days)**

- [ ] **Consolidate the mocks** into `tests/mocks/*.sh` + `mock_enable`.
- [ ] **Trim env-variable sprawl** into one documented set plus a `NM_TEST=1`
      preset (`NEBULA_UI`, `UI_MENU_*`, `USE_COLOR/ICONS`, `CERT_DIR_*`,
      `DEBUG`/`-l`, `NEBULA_RELAY`).
- [ ] **Delete legacy compat paths** (`config.yml.template` fallback, `server`
      alias, `--ask-auth`/`--ask-password`, invalid `accept` actions, unused
      helpers).
- [ ] **One module manifest** (`modules.list`) consumed by `nebula-manager`,
      `build_single.sh`, `tests/helpers.sh` and the sha256 target.

**Retire whiptail/dialog** (prerequisite, independent of Python): plain numbered
menus everywhere, keep one plain **directory browser** for picking a folder, and
keep the `ui_menu`/`ui_input`/`ui_yesno`/`ui_checklist` signatures as the seam a
Textual front-end will implement later.

**Explicitly not before the Python frame:** rewriting the bundle installers
(permanent sh/ps1 contract), a daemon/server mode, SQLite, renaming, or Textual
parity for colours/icons.

---

## Where to next?

- **Motivation & history** → [motivation.md](motivation.md)
- **User stories** → [user-stories.md](user-stories.md)
- **Development** → [development.md](development.md)
