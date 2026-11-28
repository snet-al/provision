# Bash-First Provisioning Framework (Ubuntu 24.04)

This repository supports two execution styles through the same framework:

- **Interactive mode**: `sudo ./setup.sh`
- **Config-first declarative mode**: CLI flags and host config files

The project stays **bash-first** and does **not** require Ansible or Python runtime orchestration.

## What Changed

The provisioning logic is being refactored into Ansible-like layers:

- `lib/` shared idempotent helpers and runtime framework
- `tasks/` reusable provisioning units
- `profiles/` task compositions
- `inventory/` and `orchestrate.sh` for multi-host runs over SSH
- `reports/` machine-readable JSON execution summaries
- Interactive and non-interactive flows now share the same `lib/`, `tasks/`, and `profiles/` framework

## Folder Structure

```text
.
├── lib/
│   ├── core.sh
│   ├── logging.sh
│   ├── ensure.sh
│   ├── files.sh
│   ├── services.sh
│   ├── config.sh
│   └── inventory.sh
├── tasks/
│   ├── 10-system/
│   │   ├── base.sh
│   │   └── unattended_upgrades.sh
│   ├── 20-identity/
│   │   └── user_forge.sh
│   ├── 30-security/
│   │   ├── ssh_hardening.sh
│   │   ├── firewall.sh
│   │   ├── fail2ban.sh
│   │   └── microsoft_defender.sh
│   ├── 40-container/
│   │   ├── docker.sh
│   │   ├── portainer.sh
│   │   └── smtp.sh
│   ├── 50-extensions/
│   │   └── provision_servers.sh
│   └── 90-post/
│       └── post_setup.sh
├── docker/
│   └── smtp/                    # send-only Postfix + OpenDKIM relay image
│       ├── Dockerfile
│       └── entrypoint.sh
├── profiles/
│   ├── basic.sh
│   ├── docker_host.sh
│   └── deployment_server.sh
├── hosts/
│   ├── basic.yml
│   ├── docker_host.yml
│   ├── deployment_server.yml
│   └── examples/
├── inventory/
│   ├── hosts.yml
│   ├── group_vars/
│   └── host_vars/
├── docs/
│   ├── microsoft-defender.md
│   └── security-modules-architecture.md
├── tests/
├── reports/
├── orchestrate.sh
└── setup.sh
```

## Profiles

- `basic` = base + user_forge + ssh_hardening + unattended_upgrades + firewall + fail2ban
- `docker_host` = basic + docker + portainer + smtp + post_setup
- `deployment_server` = basic + docker + portainer + `provision-servers` (both `deployment/` and `deployment-compose/` stack setups, run as root) + post_setup

`deployment_server` is the only deployment profile. Every deployment server is identical, so scaling out means
provisioning one more host with the same profile. Moving a server from the removed `multi_deployment` /
`deployment_compose` profiles is a manual checklist: `docs/profiles-and-inventory.md#migrating-from-multi_deployment--deployment_compose`.

## Deployment Servers (horizontal scaling)

New server, from the control machine (fresh VPS with a root ssh key):

1. Put shared values in the git-ignored `hosts/deployment_server.local.yml` on the control machine:
   `PORTAINER_ADMIN_PASSWORD` (or `PORTAINER_ADMIN_PASSWORD_FILE`, a path on the host), `DEPLOY_AUTHORIZED_KEYS`
   (the API's public key(s), one per line), and optionally `PROVISION_SERVERS_REPO_URL`.
2. Put per-group / per-host values in `inventory/group_vars/deployment_servers.yml` / `inventory/host_vars/<name>.yml`
   (`env:` map), e.g. `PORTAINER_ALLOWED_IPS` (the API server IP).
3. Add the host to the `deployment_servers` group in `inventory/hosts.yml` with `user: root`.
4. `./orchestrate.sh --inventory inventory/hosts.yml --limit <name>`
5. The first run stops at `provision_servers_extension` until `forge`'s generated key (printed in the log, also
   `/home/forge/.ssh/id_ed25519.pub`) has read access to `provision-servers`. Grant it and run step 4 again.
6. Optional: add the sudoers rule below and switch the host to `user: forge` so later re-runs need no root login.

## Root / forge Model

- `setup.sh` copies itself to `/opt/provision` (root:root, not writable by others; `hosts/*.local.yml` there are
  mode 600) and re-executes from that copy; provision's own scripts never run from `/home/forge/provision`.
- `/home/forge/provision` holds `provision-servers/`, cloned and pulled as `forge`. Provision runs its
  `deployment/setup.sh` and `deployment-compose/setup.sh` as root; they generate and install their systemd units
  (watchers, `provision-repo-pull.service/.timer`) with `User=forge`, so everything at runtime runs as `forge` without sudo.
  `deployment_server` also creates `/home/forge/.config/provision/git-credentials` (forge, 700) for those units.
  Note: those two setup scripts live in a forge-writable clone and run as root on every provision run.
- `orchestrate.sh` with `user: root` uploads the checkout into a `mktemp -d` dir, writes the merged per-host config
  there as `hosts/<profile>.local.yml` and runs it (which refreshes `/opt/provision`). With any other user it runs
  `sudo -n /opt/provision/setup.sh --profile <profile> --non-interactive --apply` against the installed copy and its
  root-owned config; nothing is uploaded. Required sudoers rule (`visudo -f /etc/sudoers.d/provision-forge`):

  ```
  forge ALL=(root) NOPASSWD: /opt/provision/setup.sh --profile deployment_server --non-interactive --apply
  ```

  The arguments are pinned on purpose: `--config` or `--only` from forge would let forge choose what root runs.
  New provision versions and config changes are rolled out with a `user: root` run (or `sudo ./setup.sh` by an operator).
- `deployment_server` keeps `SSH_PERMIT_ROOT_LOGIN: prohibit-password` for now. Set it to `no` once nothing logs in
  as root any more; `ssh_hardening` refuses `no` while `/root/.ssh/authorized_keys` still has keys, so remove those first.

## Portainer Shared Login

`deployment_server` runs Portainer and every server gets the same admin login:

- `PORTAINER_ADMIN_PASSWORD` (plain text, at least 12 characters, from a `.local.yml`) is written to
  `/etc/provision/portainer/admin_password` (root, 600), or `PORTAINER_ADMIN_PASSWORD_FILE` points at an existing
  file on the host. The file is mounted read-only and passed with Portainer CE's `--admin-password-file`; the value
  never appears in tracked files, logs or `docker inspect`. The admin user is `admin`.
- Portainer only applies it when its data volume is new. On an initialized instance it is ignored; change the
  password in the UI per server, or start with a fresh `portainer_data` volume.
- `PORTAINER_BIND_ADDRESS` (default `127.0.0.1`). `deployment_server` sets `0.0.0.0` and publishes
  `PORTAINER_HTTP_PORT: '9000'` (the API uses `http://<server-ip>:9000`) and 9443, but only when
  `PORTAINER_ALLOWED_IPS` (space-separated IPv4 addresses/CIDRs) is set; otherwise Portainer stays on `127.0.0.1`.
- Docker-published ports bypass ufw's INPUT rules, so the firewall task writes a `DOCKER-USER` block into
  `/etc/ufw/after.rules` that accepts the published Portainer ports (`PORTAINER_HTTPS_PORT`, and `PORTAINER_HTTP_PORT`
  when set) only from `PORTAINER_ALLOWED_IPS` and drops them for everyone else.
  Emptying the list removes the block. IPv4 only.

## SMTP Relay (docker_host)

`docker_host` builds `docker/smtp/` (Postfix + OpenDKIM, ported from `boilerplate_iac`) and runs it as
the `smtp` container on the attachable `smtp` docker network. It is send-only, DKIM-signs everything and
only accepts envelope senders `@SMTP_DOMAIN`. Put `SMTP_DOMAIN` in `hosts/docker_host.local.yml` (or
`smtp.domain` in a `--config` file); interactive runs prompt for it. Without a domain the task is skipped.

```yaml
env:
  SMTP_DOMAIN: example.com
  SMTP_RELAY_HOST: email-smtp.eu-west-1.amazonaws.com   # optional; empty = direct delivery on port 25
  SMTP_RELAY_USER: ...
  SMTP_RELAY_PASSWORD: ...
```

Apps on the host reach it as `smtp:25` by joining the network:

```yaml
services:
  app:
    environment: { MAIL_HOST: smtp, MAIL_PORT: 25, MAIL_ENCRYPTION: "null" }
    networks: [default, smtp]
networks:
  smtp:
    external: true
```

After the first run publish the records in `/etc/provision/smtp-dns.txt` (also `docker exec smtp entrypoint.sh dns`),
then `docker exec smtp entrypoint.sh test you@example.org`. The DKIM key lives in the `smtp_dkim` volume; back it up.
Set `ENABLE_SMTP: 'false'` to skip the task. Full variable list: `docs/profiles-and-inventory.md`.

## Optional Security Agent: Microsoft Defender

MDE support is available as an optional task module and is disabled by default.

- Task: `tasks/30-security/microsoft_defender.sh`
- Activation: `env.ENABLE_MDE=true`
- Behavior: idempotent install/config/health checks
- Kubernetes workers: explicit opt-in only (`ROLE_K8S_WORKER=true` + `ENABLE_MDE=true`)

Detailed guide:

- `docs/microsoft-defender.md`
- `docs/security-modules-architecture.md`
- `docs/profiles-and-inventory.md`

## Usage

### 1) Interactive Mode

```bash
sudo ./setup.sh
```

This starts profile selection prompts and runs the same framework used by non-interactive mode.

Interactive runs now require a real password for `DEFAULT_USER` (normally `forge`) so the account can use `sudo` after login. If the user does not already have a password, setup prompts for one securely during the identity task. SSH public keys are still prompted/configured separately.

### 2) Profile-Driven Non-Interactive Mode

```bash
sudo ./setup.sh --profile docker_host --non-interactive --apply
```

### Existing Servers: Run Only Some Tasks

`--only` runs the listed tasks instead of the whole profile, `--plan` shows what would change without changing anything:

```bash
cd ~/provision && git pull
sudo ./setup.sh --profile docker_host --only ssh_hardening,unattended_upgrades,fail2ban --non-interactive --plan
sudo ./setup.sh --profile docker_host --only ssh_hardening,unattended_upgrades,fail2ban --non-interactive --apply
```

`--only` runs from the current checkout and skips the handoff to `/opt/provision`. `--plan` never installs packages; it needs `yq` and `jq` already present.
Add `portainer` only on hosts that already run it. Per-host differences go in `hosts/<profile>.local.yml`; the copy in `/opt/provision/hosts/` is kept until a run from a checkout that has one replaces it.

### 3) Declarative Host Config (YAML only)

YAML configs require `yq`:

```bash
sudo ./setup.sh --config ./hosts/basic.yml --apply --non-interactive
```

Non-interactive runs cannot prompt for the `forge` password. If the target user does not already have a password set, setup now fails rather than leaving the user passwordless.

### 4) Profile Baseline Config

Each profile reads:

- `hosts/<profile>.yml` (required baseline)
- `hosts/<profile>.local.yml` (optional local override, ignored by git)

Example:

```bash
sudo ./setup.sh --profile docker_host --non-interactive --apply
```

## Config Precedence

1. CLI arguments
2. Per-host config file (`--config`)
3. `hosts/<profile>.local.yml`
4. `hosts/<profile>.yml`

## Multi-Server Orchestration

Provision from a laptop/control machine over SSH (no dedicated server):

```bash
./orchestrate.sh --inventory inventory/hosts.yml --limit docker_hosts
./orchestrate.sh --inventory inventory/hosts.yml --limit docker-01
./orchestrate.sh --inventory inventory/hosts.yml --limit docker_hosts --batch-size 2
./orchestrate.sh --inventory inventory/hosts.yml --limit docker_hosts --parallel 4
```

`orchestrate.sh` runs `setup.sh` remotely in non-interactive mode (see Root / forge Model for `user: root` vs other users),
merges per-host vars (`hosts/<profile>.local.yml` on the control machine < `inventory/group_vars/<group>.yml` <
`inventory/host_vars/<host>.yml`, each an `env:` map) and collects JSON reports. It exits non-zero when any host fails.
YAML inventories need `yq` (the Ubuntu `yq` package, jq syntax).

## Logging and Reports

- Host log file: `/var/log/provision.log`
- Local JSON report: `/opt/provision/reports/<timestamp>/<hostname>.json` (or the checkout's `reports/` for `--plan` / `--only`)

Example report:

```json
{
  "host": "docker-01",
  "profile": "docker_host",
  "ok": 12,
  "changed": 4,
  "failed": 0,
  "skipped": 3,
  "duration_sec": 41
}
```

At the end of each run, setup prints:

- `OK`
- `CHANGED`
- `FAILED`
- `SKIPPED`

## Safety / Backups

Critical file operations (for example SSH config updates) use backup helpers and keep backups under:

- `BACKUP_DIR` from config if set
- fallback `/etc/provision-backups`

Post-setup permission normalization is careful not to recursively chmod files inside user Git worktrees. Directory permissions and ownership are normalized, but regular file modes are left intact to avoid spurious Git mode changes after root-run provisioning.

## Idempotency Notes

Idempotency primitives live in `lib/ensure.sh` (`ensure_package`, `ensure_user`, `ensure_line_in_file`, `ensure_sshd_option`, `ensure_service_*`, etc.).

Re-running the same config should result in mostly `ok`/`skipped`, with minimal `changed`.

## Testing and Validation

```bash
bash tests/test_mde.sh
bash tests/test_ensure.sh
bash tests/test_config.sh
bash tests/test_inventory.sh
bash tests/test_profiles.sh
bash tests/test_smtp.sh
bash tests/test_security_tasks.sh
bash -n setup.sh orchestrate.sh lib/*.sh tasks/10-system/*.sh tasks/20-identity/*.sh tasks/30-security/*.sh tasks/40-container/*.sh tasks/50-extensions/*.sh tasks/90-post/*.sh profiles/*.sh tests/*.sh
```

- `test_config.sh` requires `yq` for YAML config parsing checks.

## Migration Notes

- Use `sudo ./setup.sh` for interactive provisioning with the new framework.
- Use `--profile` and/or `--config` for deterministic automation.
- YAML is the only supported config format.
- Keep machine-local overrides in `hosts/<profile>.local.yml`.
- For MDE examples see `hosts/examples/`.
