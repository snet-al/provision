# Profiles and Inventory

## Profiles

A profile is an ordered composition of tasks. Profiles live in `profiles/` and are selected at run time via `--profile <name>` or the `profile` field in an inventory host entry.

### `basic`

The foundation profile. Included by every other profile.

| Task | What it does |
|---|---|
| `run_base` | Installs core packages (`ca-certificates`, `curl`, `git`, `rsync`, `software-properties-common`), sets timezone |
| `run_user_forge` | Creates `DEFAULT_USER`, adds them to `sudo`, provisions `~/.ssh/authorized_keys` |
| `run_ssh_hardening` | Locks down sshd: port, root login, password auth, X11, max auth tries |
| `run_unattended_upgrades` | Enables automatic security/update patches via APT, schedules daily cron at 03:00 |
| `run_firewall` | Configures `ufw`: default deny-incoming / allow-outgoing, opens ports 22/80/443 |
| `run_fail2ban` | Installs fail2ban and applies SSH jail (configurable retries, ban time, find time) |
| `run_microsoft_defender` | **Off by default** (`ENABLE_MDE=false`). Installs and configures `mdatp` when enabled |

Config baseline: `hosts/basic.yml`

---

### `docker_host`

Extends `basic` with a Docker runtime, Portainer UI and a send-only SMTP relay.

```
profile_basic
  → run_docker
  → run_portainer
  → run_smtp
  → run_post_setup
```

| Extra task | What it adds |
|---|---|
| `run_docker` | Installs Docker CE + CLI, containerd, buildx, compose plugin; adds user to `docker` group |
| `run_portainer` | Deploys Portainer CE container on ports 9000/9443; detects and reconciles config drift |
| `run_smtp` | Builds and runs the Postfix + OpenDKIM relay container on the `smtp` network; reconciles drift |
| `run_post_setup` | Normalizes ownership and directory modes under `~/provision/` workspace |

Key defaults vs `basic`: `ENABLE_DOCKER=true`, `ENABLE_PORTAINER=true`, `ENABLE_SMTP=true` (skipped until `SMTP_DOMAIN` is set)

Config baseline: `hosts/docker_host.yml`

---

### `deployment_server`

The only deployment profile. Every deployment server is identical; scale out by provisioning another host with it.

```
profile_basic
  → run_docker
  → run_portainer
  → run_provision_servers_extension   (deployment/ then deployment-compose/, as root)
  → run_post_setup
```

| Extra task | What it adds |
|---|---|
| `run_docker` | Same as `docker_host` |
| `run_portainer` | Portainer with the shared admin password; 9000 and 9443 public only for `PORTAINER_ALLOWED_IPS` |
| `run_provision_servers_extension` | SSH key for `forge`, `~/.config/provision/git-credentials` (700), clones/pulls `provision-servers` as `forge`, writes `.server_type` (`deployment_server`), runs `deployment/setup.sh` and `deployment-compose/setup.sh` as root (they install their own `User=forge` systemd units) |

Key defaults vs `basic`: `ENABLE_DOCKER=true`, `ENABLE_PORTAINER=true`, `PORTAINER_BIND_ADDRESS=0.0.0.0` (only with an allowlist),
`SSH_PERMIT_ROOT_LOGIN=prohibit-password`, `AUTO_REBOOT=false`, `FORGE_REQUIRE_PASSWORD=false` (non-interactive runs do not fail
because `forge` has no password; `forge` then has no password sudo).

Shared values go in the git-ignored `hosts/deployment_server.local.yml`:

| Variable | Purpose |
|---|---|
| `PORTAINER_ADMIN_PASSWORD` | Shared Portainer admin password (≥ 12 chars). Or `PORTAINER_ADMIN_PASSWORD_FILE`: path of an existing file on the host |
| `PORTAINER_ALLOWED_IPS` | Space-separated IPv4 addresses/CIDRs allowed to reach Portainer on 9000/9443 (the API server). Empty = Portainer on `127.0.0.1`, ports closed |
| `DEPLOY_AUTHORIZED_KEYS` | Public key(s) of the API deploy user, one per line, added to `forge`'s `authorized_keys` |
| `PROVISION_SERVERS_REPO_URL` | Optional override of the provision-servers repo |

Config baseline: `hosts/deployment_server.yml`

`SSH_PERMIT_ROOT_LOGIN` can go to `no` once nothing logs in as root; `ssh_hardening` refuses `no` while root still has keys
in `/root/.ssh/authorized_keys`, so remove them first.

---

### Migrating from `multi_deployment` / `deployment_compose`

Those profiles were removed. Move each existing server by hand, in this order:

1. Make sure the provision-servers version that supports one server running both stacks (and ships
   `bin/migrate-server.sh`) is merged.
2. Copy the server's `hosts/multi_deployment.local.yml` / `hosts/deployment_compose.local.yml` (if any) to
   `hosts/deployment_server.local.yml` in the checkout you run from, and add `PORTAINER_ADMIN_PASSWORD`,
   `PORTAINER_ALLOWED_IPS` and `DEPLOY_AUTHORIZED_KEYS`. Keep `SSH_PERMIT_ROOT_LOGIN: prohibit-password` while Forge or
   anything else still logs in as root.
3. Run `sudo ./setup.sh --profile deployment_server --non-interactive --apply` from that checkout (or orchestrate with
   `user: root` and `profile: deployment_server`). It writes `.server_type` = `deployment_server`, runs both stack setups
   as root (they install the watcher and repo pull units), starts Portainer and copies provision to `/opt/provision`.
4. As `forge`, run provision-servers' `bin/migrate-server.sh` (see that repo for its steps).
5. Check: `systemctl status provision-deployment-watcher provision-deployment-compose-watcher`, Portainer login from the
   API server, `sudo ufw status`, `grep -A8 provision:portainer-docker-user /etc/ufw/after.rules`.
6. Optional: add the sudoers rule from the README and switch the inventory entry to `user: forge`.
7. Remove the old `hosts/multi_deployment*.yml` / `hosts/deployment_compose*.yml` local files from the server.

---

## Inventory and Hosts

### Host config files (`hosts/`)

Each profile ships a baseline YAML config in `hosts/<profile>.yml`. These files set all env variables consumed by tasks. An optional `hosts/<profile>.local.yml` (git-ignored) can override values for a specific machine without touching the baseline.

Config precedence (highest → lowest):

1. CLI arguments (`--profile`, `--config`)
2. Per-host file (`--config <path>`)
3. `hosts/<profile>.local.yml`
4. `hosts/<profile>.yml`

**Key variables declared in host configs**

| Variable | Purpose |
|---|---|
| `DEFAULT_USER` | System user created and used throughout provisioning |
| `SSH_PORT` / `SSH_MAX_AUTH_TRIES` | SSH hardening knobs |
| `SSH_PERMIT_ROOT_LOGIN` / `SSH_PASSWORD_AUTH` | SSH access policy |
| `UFW_ALLOWED_PORTS` | Space-separated ports opened by firewall task |
| `FAIL2BAN_SSH_MAXRETRY` / `FAIL2BAN_SSH_BANTIME` | Fail2ban SSH jail tuning |
| `ENABLE_DOCKER` / `ENABLE_PORTAINER` / `ENABLE_SMTP` | Toggle container tasks on/off |
| `SMTP_DOMAIN` | Sender domain for the SMTP relay; the task is skipped while empty |
| `ENABLE_FAIL2BAN` | Toggle fail2ban on/off |
| `ENABLE_MDE` | Toggle Microsoft Defender install (default `false`) |
| `PROVISION_SERVERS_REPO_URL` | Git URL for the private `provision-servers` repo (`deployment_server`) |
| `PORTAINER_BIND_ADDRESS` / `PORTAINER_ALLOWED_IPS` | Portainer bind address and the IPv4 allowlist for its port |
| `PORTAINER_ADMIN_PASSWORD` / `PORTAINER_ADMIN_PASSWORD_FILE` | Shared Portainer admin password (local config only) |
| `DEPLOY_AUTHORIZED_KEYS` | Extra public keys for `DEFAULT_USER`, one per line |
| `FORGE_REQUIRE_PASSWORD` | `false` = non-interactive runs do not fail when `DEFAULT_USER` has no password |

---

### Inventory file (`inventory/hosts.yml`)

Used by `orchestrate.sh` for multi-host runs. Structure:

```yaml
groups:
  <group-name>:
    - <host-alias>
    - ...

hosts:
  <host-alias>:
    host: <IP or hostname>
    user: <ssh user>          # root: upload + run; other: sudo -n /opt/provision/setup.sh
    profile: <profile name>
```

Per-host vars are `env:` maps in `inventory/group_vars/<group>.yml` and `inventory/host_vars/<host-alias>.yml`.
For `user: root` runs, `orchestrate.sh` merges `hosts/<profile>.local.yml` from the control machine, then every group
file of the host, then its host file (later wins), and writes the result as `hosts/<profile>.local.yml` of the uploaded
copy, which ends up as `/opt/provision/hosts/<profile>.local.yml` (root, 600). When the merge is empty nothing is written and
the host keeps its existing local config. Runs with another user use that installed config as is.

`orchestrate.sh` exits non-zero when any host fails; per-host JSON reports land in `reports/orchestrate/<timestamp>/`.

`lib/inventory.sh` exposes two functions:

| Function | What it does |
|---|---|
| `inventory_to_json <file>` | Normalises `.json` or `.yml`/`.yaml` inventory to JSON (requires `yq` for YAML) |
| `inventory_select_hosts <file> <limit>` | Resolves a `--limit` value to a list of `name host user profile` rows. Matches a single host alias first; falls back to a group name |
| `inventory_host_env_json <file> <host> [base]` | Merges `base`, the host's `group_vars` and its `host_vars` into one `{env: {...}}` |

**`--limit` resolution**

```
--limit docker-01       → resolves the single host entry
--limit docker_hosts    → resolves every host in the group
```

Output format per host (one line):

```
<alias> <ip/hostname> <user> <profile>
```

This output is consumed by `orchestrate.sh` to fan out SSH connections.

---

## Tasks

Tasks are the atomic provisioning units. They live in numbered directories under `tasks/` — the number controls execution order within a profile.

---

### `10-system/base.sh` — `run_base`

Bootstraps the minimum viable package set and system clock.

**What it does**
- Installs `ca-certificates`, `curl`, `git`, `rsync`, `software-properties-common` via `ensure_package`
- Sets system timezone via `timedatectl` when `SERVER_TIMEZONE` is defined; skipped otherwise

**Config variables**

| Variable | Default | Purpose |
|---|---|---|
| `SERVER_TIMEZONE` | _(unset)_ | Target timezone, e.g. `Europe/Tirane`. Skipped if empty |

---

### `10-system/unattended_upgrades.sh` — `run_unattended_upgrades`

Enables automatic background security patching via APT.

**What it does**
- Installs `unattended-upgrades`
- Writes `/etc/apt/apt.conf.d/50unattended-upgrades` — limits automatic upgrades to `-security` and `-updates` origins; disables automatic reboots
- Removes the old `provision:unattended-upgrades` block from `50unattended-upgrades` (older runs wrote it on one line with literal `\n`, which crashes `unattended-upgrade`)
- Writes `/etc/apt/apt.conf.d/52provision-unattended-upgrades` — security + updates origins and the automatic reboot policy
- Writes `/etc/apt/apt.conf.d/20auto-upgrades` — enables daily package list refresh and unattended upgrade
- Fails if `apt-config dump` errors or any `Origins-Pattern` entry is rejected by the installed `unattended-upgrade` parser (including `${...}` substitution), or that parser cannot be loaded or run
- Adds a cron job `0 3 * * *` that runs `unattended-upgrade -v`
- Enables and starts the `unattended-upgrades` service

| Variable | Default | Purpose |
|---|---|---|
| `AUTO_REBOOT` | `false` (`true` in `basic`/`docker_host`) | Reboot automatically when an update needs it (kernel) |
| `AUTO_REBOOT_TIME` | `04:00` | Local time for that reboot; after the 03:00 cron run |

---

### `20-identity/user_forge.sh` — `run_user_forge`

Creates the operational system user and sets up SSH access.

**What it does**
- Creates `DEFAULT_USER` if absent
- Ensures the `sudo` group exists and adds the user to it
- Creates `~/.ssh/` with mode `700` and correct ownership
- For each key in `USER_SSH_KEYS[]`: appends it to `~/.ssh/authorized_keys` (idempotent, one key per line)
- For each line of `DEPLOY_AUTHORIZED_KEYS`: validates it and appends it the same way (also in non-interactive mode); fails on an invalid key

**Config variables**

| Variable | Default | Purpose |
|---|---|---|
| `DEFAULT_USER` | `forge` | Username to create |
| `USER_SSH_KEYS` | `[]` | Bash array of public key strings to authorize |
| `DEPLOY_AUTHORIZED_KEYS` | _(empty)_ | Public keys (one per line) of the API deploy user that rsyncs/sshes as `DEFAULT_USER` |
| `FORGE_REQUIRE_PASSWORD` | `true` (`false` in `deployment_server`) | Non-interactive runs fail when `DEFAULT_USER` has no password unless this is `false` |

---

### `30-security/ssh_hardening.sh` — `run_ssh_hardening`

Enforces a hardened SSH daemon configuration.

**What it does**
- Backs up `/etc/ssh/sshd_config` and `/etc/ssh/sshd_config.d/00-provision.conf`
- Applies each option via `ensure_sshd_option` into `00-provision.conf` (sshd keeps the first value it reads, so it must sort before cloud-init's `50-cloud-init.conf`)
- Normalizes yes/no values (YAML `false` → `no`) and stops before changing anything when a value is invalid
- Stops before changing anything when `PasswordAuthentication no` is wanted but `DEFAULT_USER` has no `authorized_keys`
- Stops before changing anything when `PermitRootLogin no` is wanted but root has keys it can log in with now (e.g. Forge); set `SSH_PERMIT_ROOT_LOGIN: prohibit-password` in that host's `.local.yml` if they are needed
- Snapshots its drop-ins first and makes no changes if the snapshot cannot be taken; when `sshd -t` rejects the result or the effective config does not match, restores them and does not restart `ssh`. If the restore itself fails, the snapshot is kept and its path is logged
- Removes legacy drop-ins listed in `SSH_LEGACY_DROPINS` only when they contain nothing but options this task manages; otherwise keeps them and warns
- Restarts `ssh` only when at least one value actually changed
- Verifies the effective values with `sshd -T`, and with `sshd -T -C` as `DEFAULT_USER` and as root so `Match` blocks are applied; fails if anything overrides them and warns when other `Match` blocks exist

**Config variables**

| Variable | Default | Purpose |
|---|---|---|
| `SSH_PORT` | `22` | Port sshd listens on |
| `SSH_PERMIT_ROOT_LOGIN` | `no` (`prohibit-password` in `deployment_server`) | `yes`/`no`/`prohibit-password`. Forge-managed hosts need `prohibit-password` (set it in `.local.yml`) |
| `SSH_PASSWORD_AUTH` | `no` | `yes`/`no` |
| `SSH_X11_FORWARDING` | `no` | `yes`/`no` |
| `SSH_MAX_AUTH_TRIES` | `3` | Max authentication attempts per connection |
| `SSH_KBD_INTERACTIVE_AUTH` | `no` | `yes`/`no` |
| `SSH_LEGACY_DROPINS` | `99-provision.conf 00-hardening.conf` | Drop-ins in `sshd_config.d/` to remove |

---

### `30-security/firewall.sh` — `run_firewall`

Configures `ufw` with sensible defaults.

**What it does**
- Installs `ufw`
- Backs up existing user rule files
- Sets default incoming/outgoing policies
- Enables ufw if not already active
- Opens each port/service in `UFW_ALLOWED_PORTS` (falls back to `UFW_ALLOWED_SERVICES`, then `22 80 443`)
- When Portainer is enabled and `PORTAINER_ALLOWED_IPS` is set: writes a `provision:portainer-docker-user` block into
  `/etc/ufw/after.rules` that lets `PORTAINER_HTTPS_PORT` (and `PORTAINER_HTTP_PORT` when set) through `DOCKER-USER` only from those IPv4 addresses/CIDRs and
  drops it for everyone else (docker-published ports bypass ufw's INPUT rules), then reloads ufw. Without an allowlist the
  block is removed. Invalid entries fail the task before anything changes

**Config variables**

| Variable | Default | Purpose |
|---|---|---|
| `UFW_DEFAULT_INCOMING` | `deny` | Default policy for incoming traffic |
| `UFW_DEFAULT_OUTGOING` | `allow` | Default policy for outgoing traffic |
| `UFW_ALLOWED_PORTS` | `22 80 443` | Space-separated ports to allow |
| `UFW_ALLOWED_SERVICES` | _(unset)_ | Space-separated ufw service names (used when `UFW_ALLOWED_PORTS` is empty) |
| `PORTAINER_ALLOWED_IPS` | _(empty)_ | IPv4 addresses/CIDRs allowed to reach Portainer's HTTPS port |

---

### `30-security/fail2ban.sh` — `run_fail2ban`

Protects SSH against brute-force login attempts.

**What it does**
- Short-circuits with `skipped` when `ENABLE_FAIL2BAN=false`
- Installs `fail2ban`
- Writes `/etc/fail2ban/jail.d/sshd-hardening.conf` with the configured SSH jail
- Enables and starts the `fail2ban` service
- On every run compares the running `sshd` jail (`maxretry`, `bantime`, `findtime`) with the config, reloads when they differ, and fails if they still differ

**Config variables**

| Variable | Default | Purpose |
|---|---|---|
| `ENABLE_FAIL2BAN` | `true` | Set to `false`/`no`/`0` to skip entirely |
| `FAIL2BAN_SSH_MAXRETRY` | `3` | Failed attempts before ban |
| `FAIL2BAN_SSH_BANTIME` | `1h` | Duration of ban |
| `FAIL2BAN_SSH_FINDTIME` | `10m` | Window in which retries are counted |

---

### `30-security/microsoft_defender.sh` — `run_microsoft_defender`

Installs and configures Microsoft Defender for Endpoint (MDE/mdatp). **Disabled by default.**

**What it does**
1. Guards: skipped if `ENABLE_MDE=false` or distro is not Ubuntu
2. Installs the Microsoft APT repo and signing key, then installs `mdatp`
3. Enables and starts the `mdatp` service
4. Sets active vs passive mode (`MDE_MODE`)
5. Runs onboarding script or command if `MDE_ONBOARDING_ENABLED=true`
6. Performs a health check (installed, running, healthy flags); can fail the run when `MDE_FAIL_ON_UNHEALTHY=true`

**Config variables**

| Variable | Default | Purpose |
|---|---|---|
| `ENABLE_MDE` | `false` | Master switch |
| `MDE_MODE` | `active` | `active` or `passive` |
| `MDE_ALLOW_PASSIVE_MODE` | `false` | Must be `true` to allow passive mode |
| `MDE_ONBOARDING_ENABLED` | `false` | Run onboarding step |
| `MDE_ONBOARDING_SCRIPT` | _(unset)_ | Path to executable onboarding script |
| `MDE_ONBOARDING_COMMAND` | _(unset)_ | Shell command string for onboarding |
| `MDE_HEALTHCHECK_ENABLED` | `true` | Run health check after setup |
| `MDE_FAIL_ON_UNHEALTHY` | `false` | Exit non-zero if health check fails |
| `ROLE_K8S_WORKER` | `false` | When `true`, MDE is skipped unless `ENABLE_MDE=true` |

See `docs/microsoft-defender.md` for a detailed usage guide.

---

### `40-container/docker.sh` — `run_docker`

Installs the official Docker Engine from Docker's APT repository.

**What it does**
- Short-circuits when `ENABLE_DOCKER=false`
- Downloads and installs the Docker GPG signing key to `/etc/apt/keyrings/docker.asc`
- Adds the Docker stable APT repo
- Installs `docker-ce`, `docker-ce-cli`, `containerd.io`, `docker-buildx-plugin`, `docker-compose-plugin`
- Creates the `docker` group and adds `DEFAULT_USER` to it
- Enables and starts the `docker` service

**Config variables**

| Variable | Default | Purpose |
|---|---|---|
| `ENABLE_DOCKER` | varies by profile | Set to `false` to skip |
| `DOCKER_GPG_URL` | Docker's official URL | Override for air-gapped mirrors |

---

### `40-container/portainer.sh` — `run_portainer`

Deploys Portainer CE as a persistent Docker container.

**What it does**
- Short-circuits when `ENABLE_PORTAINER=false` or Docker is not installed
- Creates the named data volume if absent
- Pulls the image when `PORTAINER_PULL_IMAGE=true`
- Binds to `PORTAINER_BIND_ADDRESS`; anything other than `127.0.0.1` falls back to `127.0.0.1` while `PORTAINER_ALLOWED_IPS` is empty
- With `PORTAINER_ADMIN_PASSWORD` writes it to `PORTAINER_ADMIN_PASSWORD_PATH` (root, 600; never logged), or uses the existing
  `PORTAINER_ADMIN_PASSWORD_FILE`, mounts it read-only and starts Portainer with `--admin-password-file`. Portainer only uses it to
  create the `admin` user on an empty data volume; on an initialized instance it is ignored
- Detects drift in: image tag, restart policy, HTTP/HTTPS port bindings, docker socket mount, data volume mount, admin password file
- Recreates the container if any drift is detected; starts it if stopped. Fails (instead of reporting success) when removing, recreating or starting it fails
- Fails when the Docker engine is older than 28.0.0 or its version cannot be read (ports published on `127.0.0.1` can be reached by neighbouring hosts there). On such an engine it never creates or starts Portainer; it only moves an already running, public Portainer to `127.0.0.1`

**Config variables**

| Variable | Default | Purpose |
|---|---|---|
| `ENABLE_PORTAINER` | varies by profile | Set to `false` to skip |
| `PORTAINER_IMAGE` | `portainer/portainer-ce:latest` | Image to deploy |
| `PORTAINER_CONTAINER_NAME` | `portainer` | Container name |
| `PORTAINER_VOLUME_NAME` | `portainer_data` | Named volume for persistent data |
| `PORTAINER_BIND_ADDRESS` | `127.0.0.1` | Host IP the ports are published on. Non-loopback needs `PORTAINER_ALLOWED_IPS` (enforced in `DOCKER-USER`) |
| `PORTAINER_ADMIN_PASSWORD` | _(empty)_ | Shared admin password, ≥ 12 chars; local config only |
| `PORTAINER_ADMIN_PASSWORD_FILE` | _(empty)_ | Existing password file on the host; takes precedence over `PORTAINER_ADMIN_PASSWORD` |
| `PORTAINER_ADMIN_PASSWORD_PATH` | `/etc/provision/portainer/admin_password` | Where `PORTAINER_ADMIN_PASSWORD` is written |
| `PORTAINER_HTTP_PORT` | _(empty)_ (`9000` in `deployment_server`) | Host port for container port 9000; empty = not published |
| `PORTAINER_HTTPS_PORT` | `9443` | Host port mapped to container port 9443 |
| `PORTAINER_PULL_IMAGE` | `false` | Pull latest image before run |

---

### `40-container/smtp.sh` — `run_smtp`

Builds `docker/smtp/` (Alpine, Postfix + OpenDKIM, ported from `boilerplate_iac`) and runs it as a
send-only relay for every stack on the host.

**What it does**
- Short-circuits when `ENABLE_SMTP=false` or Docker is not installed
- Resolves `SMTP_DOMAIN`: config → interactive prompt (host FQDN domain offered as default); skips the task if still empty
- Renders `/etc/provision/smtp.env` (mode 600) from the `SMTP_*` variables
- Creates the `smtp_spool` / `smtp_dkim` volumes and the attachable `smtp` bridge network
- Builds the image, labelled with a hash of `docker/smtp/`; rebuilds only when those files change
- Detects drift in: image, restart policy, env file (label hash), network, volume mounts, port binding; recreates the container when any differs
- Reports `failed` when `docker run` / `docker start` fails or the container is not running afterwards
- Writes the SPF / DKIM / DMARC records to publish (one block per sender domain) to `/etc/provision/smtp-dns.txt`

Apps join the `smtp` network (`networks: smtp: external: true`) and send to `smtp:25`, no auth, no TLS
inside the network. Only envelope senders `@SMTP_ALLOWED_SENDER_DOMAINS` are accepted (rejected at `RCPT TO`).
The DKIM key is generated on first start into `smtp_dkim`; a fresh volume means a new DNS record.
If OpenDKIM is down, mail is deferred (`451`) instead of leaving unsigned, and the container exits so the restart policy revives it.

**Config variables**

| Variable | Default | Purpose |
|---|---|---|
| `ENABLE_SMTP` | `true` on `docker_host` | Set to `false` to skip |
| `SMTP_DOMAIN` | empty = skip | Mail leaves as `*@domain`; DKIM-signed for it |
| `SMTP_HOSTNAME` | `mail.$SMTP_DOMAIN` | HELO name; needs A + PTR for direct delivery |
| `SMTP_ALLOWED_SENDER_DOMAINS` | `$SMTP_DOMAIN` | Space-separated envelope-sender allowlist |
| `SMTP_ALLOWED_NETWORKS` | RFC 1918 ranges | Who may submit mail (Postfix `mynetworks`) |
| `SMTP_DKIM_SELECTOR` / `SMTP_DKIM_BITS` | `mail` / `2048` | DKIM selector and key size |
| `SMTP_MESSAGE_SIZE_LIMIT` | `26214400` | Max message size in bytes |
| `SMTP_RELAY_HOST/PORT/USER/PASSWORD` | empty / `587` | Optional upstream relay (SES, Mailgun, Postmark); empty = direct delivery |
| `SMTP_RELAY_TLS` | `true` | Require TLS to the upstream relay |
| `SMTP_DMARC_POLICY` / `SMTP_DMARC_RUA` | `quarantine` / `postmaster@$SMTP_DOMAIN` | Values printed in the DMARC record |
| `SMTP_CONTAINER_NAME` | `smtp` | Container name |
| `SMTP_IMAGE` | `provision/smtp:latest` | Image tag built from `docker/smtp` |
| `SMTP_REBUILD_IMAGE` | `false` | `true` rebuilds with `--pull --no-cache` on every run (base image and apk patches) and recreates the container |
| `SMTP_NETWORK` | `smtp` | Attachable bridge network apps join; alias `smtp` |
| `SMTP_SPOOL_VOLUME` / `SMTP_DKIM_VOLUME` | `smtp_spool` / `smtp_dkim` | Postfix queue and DKIM key volumes |
| `SMTP_ENV_FILE` | `/etc/provision/smtp.env` | Rendered env file passed to the container |
| `SMTP_HOST_PORT` / `SMTP_HOST_BIND` | empty / `127.0.0.1` | Publish port 25 on the host; empty = not published |

`--config` files may also set `docker.smtp`, `smtp.domain`, `smtp.hostname`, `smtp.relay_host`.

---

### `50-extensions/provision_servers.sh` — `run_provision_servers_extension`

Bootstraps the private `provision-servers` repository onto the machine. Only runs for `deployment_server`.

**What it does**
1. Generates an `ed25519` SSH key for `DEFAULT_USER` if absent
2. Adds `github.com` to `~/.ssh/known_hosts` via `ssh-keyscan`
3. Clones or pulls the `provision-servers` repo; prompts for manual key grant in interactive mode if access fails
4. Writes `deployment_server` to `.server_type` inside the repo
5. Creates `/home/$DEFAULT_USER/.config/provision/git-credentials` (owned by `DEFAULT_USER`, mode 700)
6. Runs `deployment/setup.sh` and then `deployment-compose/setup.sh` as root; they generate and install their systemd
   units (`provision-deployment-watcher.service`, `provision-deployment-compose-watcher.service`,
   `provision-repo-pull.service/.timer`) with `User=$DEFAULT_USER`. A missing script fails the task

**Config variables**

| Variable | Default | Purpose |
|---|---|---|
| `PROVISION_SERVERS_REPO_URL` | `git@github.com:snet-al/provision-servers.git` | SSH URL of the private repo |
| `PROVISION_SERVERS_DIR` | `/home/$DEFAULT_USER/provision/provision-servers` | Clone destination |
| `PROVISION_NON_INTERACTIVE` | `false` | When `true`, fails instead of prompting for key access |

---

### `90-post/post_setup.sh` — `run_post_setup`

Cleans up workspace permissions after all other tasks have run.

**What it does**
- Ensures `~/provision/` exists with mode `750` and owned by `DEFAULT_USER`
- Recursively sets ownership to `DEFAULT_USER:DEFAULT_USER` under that directory
- Tightens all **directory** modes to `750` — regular file modes are intentionally left untouched to avoid spurious Git mode changes after a root-run provisioning

No config variables.

---

## Profile × Task Matrix

| Task | basic | docker_host | deployment_server |
|---|:---:|:---:|:---:|
| base | ✓ | ✓ | ✓ |
| user_forge | ✓ | ✓ | ✓ |
| ssh_hardening | ✓ | ✓ | ✓ |
| unattended_upgrades | ✓ | ✓ | ✓ |
| firewall | ✓ | ✓ | ✓ |
| fail2ban | ✓ | ✓ | ✓ |
| microsoft_defender | opt-in | opt-in | opt-in |
| docker | — | ✓ | ✓ |
| portainer | — | ✓ | ✓ |
| smtp | — | ✓ | — |
| provision_servers_extension | — | — | ✓ |
| post_setup | ✓ | ✓ | ✓ |
