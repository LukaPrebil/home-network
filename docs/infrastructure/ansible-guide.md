# Ansible Reference Guide

Detailed reference for role creation, deployment patterns, and infrastructure operations. For core conventions and quick-start commands, see [CLAUDE.md](../../CLAUDE.md).

## Prerequisites

```bash
brew install ansible
ansible-galaxy collection install -r ansible/requirements.yml
```

SSH access to all managed hosts must be configured with key-based auth. The shared key is `~/.ssh/homelab_ansible` (except rpi4, which uses `~/.ssh/id_ed25519`).

## Project Structure

```
ansible/
├── site.yml                  # Main entrypoint - maps roles to hosts with tags
├── ansible.cfg               # Config: inventory path, SOPS vars plugin, SSH settings
├── group_vars/all/
│   └── secrets.sops.yml      # SOPS/age encrypted secrets (vault_* variables)
├── secrets.example.yml       # Every expected key, placeholders only
├── inventory/hosts.yml       # Static inventory - all hosts and group hierarchy
├── group_vars/               # Variables scoped to host groups
│   ├── all.yml               # Global: DNS servers, NFS paths, timezone, common packages
│   ├── proxmox_hosts.yml
│   ├── lxc.yml
│   ├── vms.yml
│   ├── haos.yml
│   └── cloudinit_template.yml
├── host_vars/                # Variables scoped to individual hosts
│   ├── n5p.yml               # Proxmox hypervisor
│   ├── tn-storage.yml        # TrueNAS
│   └── traefik.yml           # Traefik reverse proxy
├── roles/                    # All automation logic lives here
│   ├── common/               # Base config: packages, users, DNS, timezone, security
│   ├── docker/               # Docker + Docker Compose install, NFS mounts
│   ├── proxmox/              # Proxmox host tuning (network, storage, system)
│   ├── traefik/              # Traefik reverse proxy (Jinja2 Docker Compose)
│   ├── immich/               # Immich photo manager (GPU accel, NFS, Compose)
│   ├── monitoring-stack/     # Prometheus + Grafana + Loki (Compose)
│   ├── node-exporter/        # Native binary install (no Docker)
│   ├── alloy/                # Grafana Alloy agent (native binary)
│   ├── adguard/              # AdGuard Home DNS (native binary on LXC, Docker on rpi4)
│   ├── jellyfin/             # Jellyfin Media Server (Compose)
│   ├── arr-stack/            # Sonarr, Radarr, Prowlarr (Compose)
│   ├── omada-controller/     # TP-Link Omada SDN (native .deb install)
│   ├── autoheal/             # Auto-restart unhealthy containers (Compose)
│   ├── otbr/                 # OpenThread Border Router (Compose)
│   ├── matter-server/        # matterjs-server Matter controller (Compose)
│   ├── uptime-kuma/          # Uptime monitoring (Compose, iSCSI storage from TrueNAS)
│   ├── ddns-updater/         # Dynamic DNS (Compose)
│   ├── pds/                  # ATProto PDS (Compose, iSCSI storage from TrueNAS)
│   ├── ha-mcp/               # Home Assistant MCP server (Compose)
│   ├── paperless-ngx/        # Document management (Compose)
│   └── octoeverywhere/       # 3D printer remote access (Compose)
└── provision-*.yml / setup-*.yml  # One-time provisioning playbooks (kept separate)
```

## Inventory & Host Groups

Defined in `inventory/hosts.yml`. Group hierarchy:

```
all
├── proxmox_hosts        → n5p
├── truenas_hosts        → tn-storage
├── docker_hosts         → containers, rpi4
├── lxc_containers       → immich, traefik, omada, adguard, monitoring, media, hermes
├── haos_hosts           → haos (not SSH-managed)
├── media_hosts          → media
├── arr_stack_hosts      → containers
├── monitoring_hosts     → monitoring
├── adguard_hosts        → adguard, rpi4
├── hermes_hosts         → hermes (LXC 206, provisioned 2026-09-20)
├── unprovisioned_hosts  → (empty; the group stays for the next deliberate deferral)
├── linux_servers        → proxmox_hosts + truenas_hosts + docker_hosts + lxc_containers + adguard_hosts
└── monitoring_agents    → proxmox_hosts + docker_hosts + lxc_containers
```

Key: `linux_servers` is the common role target. `monitoring_agents` gets node-exporter + alloy.
`unprovisioned_hosts` holds hosts that are declared in IaC but absent on n5p; the plays and the
Prometheus target lists subtract that group, so a full converge does not end on an unreachable host.
The group is empty today (hermes left it when `provision-lxc.yml` created LXC 206) and stays in the
inventory so the next deliberate deferral has a home. Move a host out of the group when
`provision-lxc.yml` creates it.

hermes is a member of `lxc_containers`, so it also inherits `linux_servers` and `monitoring_agents`.
A full converge therefore installs node-exporter and alloy on LXC 206 and Prometheus starts scraping
it. The hermes deployment plan listed scrape targets for hermes as out of scope, so this is an open
decision rather than a settled one; neither agent is installed on the host yet, because no full
converge has run since it was provisioned.

**HAOS**: runs as a Proxmox VM (192.168.30.144), not SSH-managed. Managed via ha-mcp MCP tools, not Ansible.

## SSH Host Keys

Fleet host keys are pinned in the repo-tracked `ansible/known_hosts`, matched by the IP in `ansible_host`. The policy lives in `group_vars/all/main.yml` as `ansible_ssh_common_args`: a changed key on a pinned IP fails the converge; a new IP pins on first contact (`accept-new`) and the entry lands in `ansible/known_hosts` - commit it after such a run.

- Provision playbooks refresh the pin for guests they (re)build via `refresh-pinned-host-key.yml` (keyscan, then `ssh-keygen -R`, then re-pin). `provision-rpi4.yml` runs the refresh as a pre-play for the re-flashed-SD-card case.
- After an OS reinstall outside the provision playbooks, re-scan manually: `ssh-keyscan -t ed25519 <ip>` and replace that host's line in `ansible/known_hosts`.
- Keys in the file are public keys, and the IPs are already published in `inventory/hosts.yml`; the tracked file adds no new exposure.

## Running Playbooks

Secrets are decrypted by the SOPS vars plugin configured in `ansible.cfg`; there is no
vault password and no `--ask-vault-pass`. See **Secrets** below.

```bash
# Full convergence (all hosts, all roles)
ansible-playbook site.yml

# Single service by tag
ansible-playbook site.yml --tags traefik

# Multiple related services
ansible-playbook site.yml --tags media              # Jellyfin + Arr
ansible-playbook site.yml --tags pds                # ATProto PDS

# Scope to one host
ansible-playbook site.yml --limit immich

# Skip TrueNAS (no apt - common role fails)
ansible-playbook site.yml --limit 'all:!tn-storage'

# Dry run
ansible-playbook site.yml --tags traefik --check --diff
```

## Deployment Patterns

**Most services**: Jinja2 template → `docker-compose.yml` → `docker_compose_v2` module.
Role structure: `tasks/main.yml` includes subtasks (`directories.yml`, `deploy.yml`), `defaults/main.yml` for version pins, `handlers/main.yml` for restarts, `templates/` for Compose and config files.

**Web-configured services** (a service that keeps its own config in a database or JSON file): the role owns only the fields it declares, reads them back, rewrites on drift, and restarts through a handler because the file is bind-mounted. `arr_stack` is the worked example: Seerr's Radarr, Sonarr, and Jellyfin endpoints live in `/opt/arr-stack/config/overseerr/settings.json`, so `tasks/seerr_settings.yml` compares only those keys, writes with the file's existing owner and mode, and then proves the endpoints answer from inside the container. Compare only the declared keys - Seerr rewrites the file in its own shape on every save, so a whole-document comparison would report drift forever.

**Assert what cannot be written.** Seerr fixes its media server type during setup and offers no path to change it afterwards: the settings menu renders Plex *or* Jellyfin/Emby depending on `main.mediaServerType`, and the Jellyfin login refuses unless the type matches. Switching servers is therefore a deliberate `/setup` run - set `main.mediaServerType` to `4` (`NOT_CONFIGURED`) and `public.initialized` to `false`, restart, then complete `/setup` with the Jellyfin admin - and the role only asserts the result (`main.mediaServerType` is Jellyfin, every declared library is enabled with a real 32-character item id). A re-initialised instance that falls back to Plex fails the play instead of silently losing availability tracking.

**Native binary installs** (no Docker): AdGuard Home on LXC, node-exporter, Alloy, Omada Controller (.deb).

**iSCSI storage** (instead of NFS): For services that use SQLite or require POSIX file locking, use iSCSI zvols from TrueNAS instead of NFS. The PDS and Uptime Kuma roles demonstrate this pattern - zvol defined in `host_vars/tn-storage.yml`, iSCSI target created via `configure-truenas.yml`, client setup in `roles/<service>/tasks/iscsi.yml`, data mounted at `/mnt/<service>`. Compose files stay on NFS at `/srv/docker/<service>/`.

**Blind sources** (a service that can keep every liveness signal green while delivering nothing): give the role a throughput check, not another liveness probe. `taptap_mqtt` is the worked example - a watchdog sidecar exports a value read out of the payload, and the deploy reconnects once and then fails with an upstream diagnosis. The reasoning, and the four earlier cases, are in `docs/infrastructure/monitoring-stack.md`.

## Secrets

All secrets live in `group_vars/all/secrets.sops.yml`, encrypted with SOPS and an
age recipient (ADR 0006). Variable naming keeps the `vault_` prefix.

```yaml
# In secrets.sops.yml (encrypted values, readable key names)
vault_database_password: ENC[AES256_GCM,data:...,type:str]

# In role defaults or group_vars (plaintext reference)
db_password: "{{ vault_database_password }}"
```

**Initial setup** (once per control node): the private age key lives at
`~/.config/sops/age/keys.txt` and never enters git. `.sops.yaml` holds only the
public recipient, which is safe to commit.

**Managing secrets**:
```bash
sops ansible/group_vars/all/secrets.sops.yml      # edit in place
sops -d group_vars/all/secrets.sops.yml           # read
sops exec-env iac/secrets.sops.yaml 'tofu ...'    # run a command with the IaC keys
```

The `sops` CLI is not told about the key path by `ansible.cfg` (that setting is
for the Ansible vars plugin only), so a bare `sops` invocation needs
`SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt` exported.

**Dollar sign escaping**: Docker Compose env vars containing `$` must be escaped for Docker's interpolation:
```yaml
password: "{{ vault_some_password | replace('$', '$$') }}"
```

## Version Management

- Pin exact versions in role `defaults/main.yml` - never use `latest`
- **cAdvisor**: image is `ghcr.io/google/cadvisor`, tags have **no `v` prefix** (e.g., `v0.51.0` is wrong, `0.51.0` is correct)
- **AdGuard Home**: schema auto-migrates on binary upgrade - just update the version variable
- When bumping versions, update the variable in `defaults/main.yml` and re-run with the appropriate tag
- **`ca-certificates` is the one package deliberately on `state: latest`** (`roles/common/tasks/packages.yml`, marked `# noqa: package-latest`). A pin buys nothing for a trust store: a stale bundle keeps trusting roots the distribution has pulled, and the failure is silent. Distros publish root removals as package updates (USN-8944-1 and DSA-6572-1 pulled the two roots that cross-signed the compromised eMudhra CA), so the role tracks the candidate and stays idempotent. Two consequences worth knowing: long-running Go services cache the system pool at first use, so `traefik`, `crowdsec`, `adguard` and `pds` need a restart before a new bundle takes effect, and container images carry their own copy of the store, so they only move when rebuilt upstream.

## Provisioning Pattern (Multi-Play)

Provisioning playbooks (`provision-*.yml`) follow a strict multi-play pattern:

1. **Play 1 - Create resource**: target hypervisor (`hosts: n5p`), use `community.general.proxmox_kvm` or `proxmox`, `register` the result
2. **Play 2 - Add to inventory**: `ansible.builtin.add_host` into a temporary group
3. **Play 3 - Wait for ready**: `ansible.builtin.wait_for_connection`
4. **Play 4 - Configure**: apply roles (`common`, `docker`, service roles)

These stay as separate playbooks - they are one-time operations, not part of `site.yml`.

## Guest Startup Ordering (n5p)

Every guest's root disk lives on `truenas-vms` (NFS from the TrueNAS VM)
except TrueNAS itself, so boot order is storage-driven:

| Order | Guests | Why |
|---|---|---|
| 1 | TrueNAS VM 100 (`up=120` + NFS-gate hookscript) | Provides NFS for everything else |
| 2 | containers VM 111, HAOS VM 102, LXCs 200 and 211-215 | Need `truenas-vms` NFS |
| 3 | dev VM 148, hermes LXC 206 | Need order=2 services (DNS, ha-mcp) |

**Invariant: TrueNAS stays ALONE in startup order=1.** Its post-start
hookscript (`local:snippets/truenas-nfs-gate.sh`, deployed by
`provision-truenas.yml`) delays the *next* order group until storage is
genuinely **writable**, not merely answering: it probes a create/write/remove
cycle on each guest-backing mount, because `showmount` replies during the NFS
server's 90 s NFSv4 grace period while every guest disk open is still being
refused. Guests sharing order=1 would start concurrently, ungated. See ADR 0009
and `docs/infrastructure/n5p-power-recovery.md`.

`startall` never retries a guest whose start failed, and reports `TASK OK`
anyway, so `pve-autostart-reconcile.service` sweeps afterwards and starts
anything left down. It is boot-only, so `onboot: 1` must mean "should be
running".

`onboot`/`startup` are declared in `vars/vms.yml`, `vars/haos.yml`,
`vars/lxc.yml` and are reconciled on every run (create-time-only before
2026-07-22):

```bash
ansible-playbook provision-vms.yml --tags vm-startup-reconcile     # VMs 111, 148
ansible-playbook provision-haos.yml --tags haos-startup-reconcile  # VM 102 (qm only, guest untouched)
ansible-playbook provision-lxc.yml --tags lxc-startup-reconcile    # declared LXCs; skips unprovisioned_hosts (empty)
ansible-playbook provision-truenas.yml                             # VM 100 knobs + gate hookscript
ansible-playbook site.yml --tags autostart-reconcile --limit n5p   # reconciler unit
```

## PostgreSQL Major Version Upgrades (Docker)

Major PostgreSQL upgrades (e.g., 14→18) require a full dump and restore - the data files are not compatible across major versions.

### Procedure

1. **Dump**: `docker exec -t <container> pg_dumpall --clean --if-exists --username=<user> | gzip > dump.sql.gz`
2. **Stop the stack**: `docker compose down`
3. **Preserve old data**: `mv database/ database-old-backup/` and create a fresh empty `database/`
4. **Update the image tag** and volume mount (PG18 changed PGDATA - see below), then deploy
5. **Restore**: pipe the dump into `psql` with the `search_path` fix

### Restore command

```bash
gunzip < dump.sql.gz \
  | sed "s/SELECT pg_catalog.set_config('search_path', '', false);/SELECT pg_catalog.set_config('search_path', 'public, vectors', true);/g" \
  | docker exec -i <container> psql --username=<user> --dbname=postgres
```

**`--dbname=postgres` is critical.** Without it, psql connects to the database matching the username (e.g., `immich`). The dump contains `DROP DATABASE immich;` which silently fails if psql is connected to that same database - the restore appears to succeed but all tables end up empty.

### PG18 volume mount change

PostgreSQL 18 changed PGDATA from `/var/lib/postgresql/data` to `/var/lib/postgresql/18/docker`. Update the Docker volume mount accordingly:

```yaml
# PG14
- /path/to/data:/var/lib/postgresql/data

# PG18
- /path/to/data:/var/lib/postgresql
```

### Immich-specific notes

- The `sed` fixes `pg_dumpall` resetting `search_path` to empty, which breaks Immich
- The Immich PG image switched from pgvecto.rs to pgvector - if the dump contains `CREATE EXTENSION vectors` it will error harmlessly on PG18
- Immich v2.5.5+ is required for reliable backup/restore
